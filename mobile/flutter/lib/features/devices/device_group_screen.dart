import 'package:material_ui/material_ui.dart';

import '../../core/models/device.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/device_icon_widget.dart';
import '../../widgets/shift_chrome.dart';
import '../../widgets/shift_rows.dart';
import '../../widgets/shift_states.dart';
import 'device_detail_screen.dart';
import 'device_models.dart';
import 'devices_widgets.dart';

enum _GroupStatusSegment { offline, online }

/// Shift drill-in list for a single device group (matches `group-light.png`).
///
/// Strictly capped at <=100 rendered rows, with inline search, true-count
/// header, `Online`/`Offline` pill switcher (defaulting to Online), `/24`
/// network and vendor filter pills, simultaneous 5-minute outage clusters,
/// and a quiet grey folded row for >30d stale devices.
class DeviceGroupScreen extends StatefulWidget {
  const DeviceGroupScreen({
    super.key,
    required this.title,
    required this.devices,
    required this.now,
    this.dataSource,
    this.isQuiet30d = false,
    this.onOpenDevice,
    this.totalCount,
    this.offlineCount,
    this.onlineCount,
    this.groupBy,
    this.initialShowOnline = true,
    this.allowOfflineClustering = true,
    this.onLoadSegment,
    this.preloadedSegmentOnline,
  });

  final String title;
  final List<DeviceRecord> devices;
  final DateTime now;
  final DevicesDataSource? dataSource;
  final bool isQuiet30d;
  final ValueChanged<DeviceRecord>? onOpenDevice;
  final int? totalCount;
  final int? offlineCount;
  final int? onlineCount;
  final DeviceGroupBy? groupBy;

  /// Defaults to `true` so groups open on Online devices first. Pass `false`
  /// when drilling straight into offline devices (e.g. `"N offline >"`).
  final bool initialShowOnline;

  /// Controls whether large offline sets (`> 20` devices) group simultaneous
  /// outages into `"Went offline together"` rows. Set `false` inside cluster
  /// drill-ins so tapping a cluster always lists individual devices.
  final bool allowOfflineClustering;

  /// Optional segment loader invoked when toggling between Online and Offline
  /// so large groups fetch up to 100 devices for each segment independently.
  final Future<List<DeviceRecord>> Function(bool online)? onLoadSegment;

  /// When non-null, [devices] is the server's answer for the Online (`true`)
  /// or Offline (`false`) segment, so that segment is not fetched again even
  /// when it came back empty.
  final bool? preloadedSegmentOnline;

  @override
  State<DeviceGroupScreen> createState() => _DeviceGroupScreenState();
}

class _DeviceGroupScreenState extends State<DeviceGroupScreen> {
  final TextEditingController _searchController = TextEditingController();
  final Map<_GroupStatusSegment, List<DeviceRecord>> _segmentCache =
      <_GroupStatusSegment, List<DeviceRecord>>{};
  final Set<_GroupStatusSegment> _segmentLoading = <_GroupStatusSegment>{};
  final Map<_GroupStatusSegment, String> _segmentErrors =
      <_GroupStatusSegment, String>{};
  String _query = '';
  String? _selectedNetwork;
  String? _selectedVendor;
  late _GroupStatusSegment _segment;
  bool _expandedOneByOne = false;
  bool _showQuiet30d = false;

  @override
  void initState() {
    super.initState();
    final counts = _localCounts(widget.devices);
    final off = widget.offlineCount ?? counts.offline;
    final on = widget.onlineCount ?? counts.online;
    final startOnline = widget.initialShowOnline
        ? !(on == 0 && off > 0)
        : false;
    _segment = startOnline
        ? _GroupStatusSegment.online
        : _GroupStatusSegment.offline;
    if (widget.onLoadSegment != null && !widget.isQuiet30d) {
      final preloaded = widget.preloadedSegmentOnline;
      if (preloaded != null) {
        final segment = preloaded
            ? _GroupStatusSegment.online
            : _GroupStatusSegment.offline;
        _segmentCache[segment] = _filterDevicesForSegment(
          widget.devices,
          segment,
        );
      }
      if (!_segmentCache.containsKey(_segment)) {
        final matching = _filterDevicesForSegment(widget.devices, _segment);
        if (matching.isNotEmpty) {
          _segmentCache[_segment] = matching;
        } else {
          _fetchSegment(_segment);
        }
      }
    }
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  List<DeviceRecord> _filterDevicesForSegment(
    List<DeviceRecord> input,
    _GroupStatusSegment segment,
  ) {
    return input
        .where((d) {
          final presence = effectiveDevicePresence(d, widget.now);
          if (segment == _GroupStatusSegment.online) {
            return presence == DevicePresence.online;
          }
          return presence != DevicePresence.online;
        })
        .toList(growable: false);
  }

  List<DeviceRecord> get _activeSourceDevices {
    if (widget.onLoadSegment == null || widget.isQuiet30d) {
      return widget.devices;
    }
    final cached = _segmentCache[_segment];
    if (cached != null) return cached;
    return _filterDevicesForSegment(widget.devices, _segment);
  }

  void _selectSegment(_GroupStatusSegment next) {
    if (_segment == next) return;
    setState(() => _segment = next);
    if (widget.onLoadSegment != null &&
        !_segmentCache.containsKey(next) &&
        !_segmentLoading.contains(next)) {
      _fetchSegment(next);
    }
  }

  Future<void> _fetchSegment(_GroupStatusSegment segment) async {
    final loader = widget.onLoadSegment;
    if (loader == null) return;
    _segmentLoading.add(segment);
    _segmentErrors.remove(segment);
    if (mounted) {
      setState(() {});
    }
    try {
      final rows = await loader(segment == _GroupStatusSegment.online);
      if (!mounted) return;
      setState(() {
        _segmentCache[segment] = rows;
        _segmentLoading.remove(segment);
        _segmentErrors.remove(segment);
      });
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _segmentLoading.remove(segment);
        _segmentErrors[segment] = sanitizeShiftErrorMessage(err.toString());
      });
    }
  }

  ({int offline, int online, int stale}) _localCounts(
    List<DeviceRecord> devices,
  ) {
    var offline = 0;
    var online = 0;
    var stale = 0;
    for (final d in devices) {
      switch (effectiveDevicePresence(d, widget.now)) {
        case DevicePresence.offline:
        case DevicePresence.unknown:
          offline++;
        case DevicePresence.online:
          online++;
        case DevicePresence.notSeenOver30Days:
          stale++;
      }
    }
    return (offline: offline, online: online, stale: stale);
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

  void _openCluster(_OutageCluster cluster) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => DeviceGroupScreen(
          title: _unitLabel(),
          devices: cluster.devices,
          now: widget.now,
          dataSource: widget.dataSource,
          groupBy: widget.groupBy,
          initialShowOnline: false,
          allowOfflineClustering: false,
          onOpenDevice: widget.onOpenDevice,
        ),
      ),
    );
  }

  String _unitLabel() {
    final lower = widget.title.trim().toLowerCase();
    if (widget.groupBy == DeviceGroupBy.type && lower.isNotEmpty) {
      return lower;
    }
    return 'devices';
  }

  bool get _showTypeIcon {
    if (widget.isQuiet30d) return false;
    if (widget.groupBy == DeviceGroupBy.type) return true;
    if (widget.groupBy != null) return false;
    return deviceIconKindForGroupLabel(widget.title) !=
        ShiftDeviceIcons.fallbackKind;
  }

  List<DeviceRecord> _applyPillFilters(List<DeviceRecord> input) {
    return input
        .where((d) {
          if (_selectedNetwork != null &&
              networkPrefixFor(d.ip) != _selectedNetwork) {
            return false;
          }
          if (_selectedVendor != null && vendorFor(d) != _selectedVendor) {
            return false;
          }
          return true;
        })
        .toList(growable: false);
  }

  Future<void> _pickFilterOption({
    required String title,
    required String allLabel,
    required Map<String, int> counts,
    required String? current,
    required ValueChanged<String?> onSelected,
  }) async {
    final entries = counts.entries.toList(growable: false)
      ..sort((a, b) {
        final c = b.value.compareTo(a.value);
        return c != 0 ? c : a.key.toLowerCase().compareTo(b.key.toLowerCase());
      });
    final palette = ShiftPalette.of(context);
    await showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                ShiftSpacing.medium,
                ShiftSpacing.side,
                ShiftSpacing.small,
              ),
              child: Text(
                title,
                style: ShiftTypography.narrow.sheetTitle.toTextStyle(
                  color: palette.colors.ink,
                  platform: palette.platform,
                ),
              ),
            ),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: <Widget>[
                  ShiftRow(
                    title: allLabel,
                    trailing: ShiftTrailing.none,
                    value: current == null ? 'Selected' : null,
                    onTap: () {
                      Navigator.of(sheetContext).pop();
                      onSelected(null);
                    },
                  ),
                  const ShiftHairlineDivider(),
                  for (var i = 0; i < entries.length; i++) ...<Widget>[
                    ShiftRow(
                      title: entries[i].key,
                      value: formatDeviceCount(entries[i].value),
                      onTap: () {
                        Navigator.of(sheetContext).pop();
                        onSelected(entries[i].key);
                      },
                    ),
                    if (i < entries.length - 1) const ShiftHairlineDivider(),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Map<String, int> _networkCounts() {
    final map = <String, int>{};
    for (final d in _activeSourceDevices) {
      final key = networkPrefixFor(d.ip);
      map[key] = (map[key] ?? 0) + 1;
    }
    return map;
  }

  Map<String, int> _vendorCounts() {
    final map = <String, int>{};
    for (final d in _activeSourceDevices) {
      final key = vendorFor(d);
      map[key] = (map[key] ?? 0) + 1;
    }
    return map;
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final sourceDevices = _activeSourceDevices;
    final localCounts = _localCounts(sourceDevices);
    final headerTotal = widget.totalCount ?? widget.devices.length;
    final hasServerCounts = widget.totalCount != null && widget.totalCount! > 0;
    final filtersActive =
        _query.trim().isNotEmpty ||
        _selectedNetwork != null ||
        _selectedVendor != null;
    final isLoadingSegment =
        !widget.isQuiet30d && _segmentLoading.contains(_segment);
    final segmentError = widget.isQuiet30d ? null : _segmentErrors[_segment];

    final filtered = filterDevicesBySearch(
      _applyPillFilters(sourceDevices),
      _query,
    );
    final sorted = sortDevicesOfflineFirst(filtered, now: widget.now);

    final active = <DeviceRecord>[];
    final offlineItems = <DeviceRecord>[];
    final onlineItems = <DeviceRecord>[];
    final stale30d = <DeviceRecord>[];

    if (widget.isQuiet30d) {
      active.addAll(sorted);
    } else {
      for (final d in sorted) {
        final presence = effectiveDevicePresence(d, widget.now);
        if (presence == DevicePresence.notSeenOver30Days) {
          stale30d.add(d);
        } else {
          active.add(d);
          if (presence == DevicePresence.online) {
            onlineItems.add(d);
          } else {
            offlineItems.add(d);
          }
        }
      }
    }

    final displayOfflineCount =
        (hasServerCounts &&
            (!filtersActive || _segment != _GroupStatusSegment.offline))
        ? (widget.offlineCount ?? localCounts.offline)
        : offlineItems.length;
    final displayOnlineCount =
        (hasServerCounts &&
            (!filtersActive || _segment != _GroupStatusSegment.online))
        ? (widget.onlineCount ?? localCounts.online)
        : onlineItems.length;
    final onlineSegment = _segment == _GroupStatusSegment.online;
    final segmentRowCount = onlineSegment
        ? onlineItems.length
        : offlineItems.length;
    final segmentServerTotal = onlineSegment
        ? displayOnlineCount
        : displayOfflineCount;
    final serverCapTotal =
        widget.onLoadSegment != null &&
            !widget.isQuiet30d &&
            hasServerCounts &&
            !filtersActive &&
            segmentServerTotal > segmentRowCount
        ? segmentServerTotal
        : null;
    final wasCapped =
        serverCapTotal != null || active.length > maxVisibleDeviceRows;
    final capShown = serverCapTotal == null
        ? maxVisibleDeviceRows
        : (segmentRowCount < maxVisibleDeviceRows
              ? segmentRowCount
              : maxVisibleDeviceRows);
    final capTotal = serverCapTotal ?? active.length;

    final headerText = (!widget.isQuiet30d && headerTotal > 0)
        ? '${formatDeviceCount(headerTotal)} ${widget.title.toLowerCase()}'
        : widget.title;
    final searchHint = (!widget.isQuiet30d && headerTotal > 0)
        ? 'Search ${formatDeviceCount(headerTotal)} ${widget.title.toLowerCase()}'
        : 'Search in ${widget.title}';

    final cappedOffline = capDeviceRows(offlineItems);
    final cappedOnline = capDeviceRows(onlineItems);
    final shouldCluster =
        widget.allowOfflineClustering && cappedOffline.length > 20;
    final clusters = shouldCluster
        ? _clusterOutages(cappedOffline, widget.now)
              .where((c) => c.devices.length < cappedOffline.length)
              .toList(growable: false)
        : const <_OutageCluster>[];
    final clusteredUids = <String>{
      for (final c in clusters)
        for (final d in c.devices) d.uid,
    };
    final oneByOne = cappedOffline
        .where((d) => !clusteredUids.contains(d.uid))
        .toList(growable: false);
    final visibleOneByOne = _expandedOneByOne
        ? oneByOne
        : oneByOne.take(20).toList(growable: false);
    final hiddenOneByOne = oneByOne.length - visibleOneByOne.length;
    final unit = _unitLabel();

    final listIsEmpty = widget.isQuiet30d
        ? active.isEmpty
        : (_segment == _GroupStatusSegment.offline
              ? cappedOffline.isEmpty && stale30d.isEmpty
              : cappedOnline.isEmpty && stale30d.isEmpty);

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: SafeArea(
        bottom: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                8,
                ShiftSpacing.side,
                10,
              ),
              child: Row(
                children: <Widget>[
                  ShiftCircleButton(
                    icon: Icons.chevron_left_rounded,
                    tooltip: 'Back',
                    onPressed: () => Navigator.of(context).maybePop(),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: KeyedSubtree(
                      key: const ValueKey<String>('devices_search_field'),
                      child: ShiftPillSearchField(
                        controller: _searchController,
                        hintText: searchHint,
                        onChanged: (value) => setState(() => _query = value),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                2,
                ShiftSpacing.side,
                12,
              ),
              child: Row(
                children: <Widget>[
                  if (_showTypeIcon) ...<Widget>[
                    DeviceIconWidget(
                      kind: deviceIconKindForGroupLabel(widget.title),
                      size: 36,
                      color: palette.colors.ink,
                      semanticsLabel: widget.title,
                    ),
                    const SizedBox(width: 12),
                  ],
                  Expanded(
                    child: Text(
                      headerText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ShiftTypography.narrow.pageTitle
                          .toTextStyle(
                            color: palette.colors.ink,
                            platform: palette.platform,
                          )
                          .copyWith(fontSize: 34, height: 1.05),
                    ),
                  ),
                ],
              ),
            ),
            if (!widget.isQuiet30d) ...<Widget>[
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: ShiftSpacing.side,
                ),
                child: ShiftPillSegmentedControl<_GroupStatusSegment>(
                  options: <ShiftSegmentOption<_GroupStatusSegment>>[
                    ShiftSegmentOption<_GroupStatusSegment>(
                      value: _GroupStatusSegment.online,
                      label: 'Online ${formatDeviceCount(displayOnlineCount)}',
                    ),
                    ShiftSegmentOption<_GroupStatusSegment>(
                      value: _GroupStatusSegment.offline,
                      label:
                          'Offline ${formatDeviceCount(displayOfflineCount)}',
                    ),
                  ],
                  selected: _segment,
                  onChanged: _selectSegment,
                ),
              ),
              const SizedBox(height: 12),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(
                  horizontal: ShiftSpacing.side,
                ),
                child: Row(
                  children: <Widget>[
                    _FilterDropdownPill(
                      key: const ValueKey<String>('group_network_filter_pill'),
                      label: _selectedNetwork ?? 'All networks',
                      active: _selectedNetwork != null,
                      onTap: () => _pickFilterOption(
                        title: 'Filter by network',
                        allLabel: 'All networks',
                        counts: _networkCounts(),
                        current: _selectedNetwork,
                        onSelected: (v) => setState(() => _selectedNetwork = v),
                      ),
                    ),
                    const SizedBox(width: 8),
                    _FilterDropdownPill(
                      key: const ValueKey<String>('group_vendor_filter_pill'),
                      label: _selectedVendor ?? 'All vendors',
                      active: _selectedVendor != null,
                      onTap: () => _pickFilterOption(
                        title: 'Filter by vendor',
                        allLabel: 'All vendors',
                        counts: _vendorCounts(),
                        current: _selectedVendor,
                        onSelected: (v) => setState(() => _selectedVendor = v),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
            ],
            if (wasCapped)
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  ShiftSpacing.side,
                  0,
                  ShiftSpacing.side,
                  ShiftSpacing.small,
                ),
                child: Text(
                  'Showing first $capShown of ${formatDeviceCount(capTotal)}. Search to narrow down.',
                  key: const ValueKey<String>('group_cap_notice'),
                  style: ShiftTypography.caption.toTextStyle(
                    color: palette.colors.muted,
                    platform: palette.platform,
                  ),
                ),
              ),
            if (isLoadingSegment)
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  ShiftSpacing.side,
                  0,
                  ShiftSpacing.side,
                  ShiftSpacing.small,
                ),
                child: Row(
                  key: const ValueKey<String>('group_segment_loading'),
                  children: <Widget>[
                    SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: palette.colors.brand,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      _segment == _GroupStatusSegment.online
                          ? 'Loading online devices...'
                          : 'Loading offline devices...',
                      style: ShiftTypography.caption.toTextStyle(
                        color: palette.colors.muted,
                        platform: palette.platform,
                      ),
                    ),
                  ],
                ),
              ),
            Expanded(
              child: isLoadingSegment && listIsEmpty
                  ? ListView.separated(
                      padding: const EdgeInsets.all(ShiftSpacing.side),
                      itemCount: 4,
                      separatorBuilder: (_, _) =>
                          const SizedBox(height: ShiftSpacing.medium),
                      itemBuilder: (_, _) => ShiftSkeleton.block(height: 56),
                    )
                  : segmentError != null && listIsEmpty
                  ? ShiftErrorView(
                      message: segmentError,
                      onRetry: () => _fetchSegment(_segment),
                    )
                  : listIsEmpty
                  ? ShiftEmptyView(
                      icon: Icons.search_off_rounded,
                      title: 'No matching devices',
                      actionLabel: filtersActive ? 'Clear filters' : null,
                      onAction: filtersActive
                          ? () {
                              _searchController.clear();
                              setState(() {
                                _query = '';
                                _selectedNetwork = null;
                                _selectedVendor = null;
                              });
                            }
                          : null,
                    )
                  : ListView(
                      key: const ValueKey<String>('device_group_list'),
                      padding: const EdgeInsets.only(bottom: 96),
                      children: <Widget>[
                        if (widget.isQuiet30d)
                          ..._buildDeviceRows(capDeviceRows(active))
                        else if (_segment ==
                            _GroupStatusSegment.offline) ...<Widget>[
                          if (clusters.isEmpty)
                            ..._buildDeviceRows(cappedOffline)
                          else ...<Widget>[
                            const _SectionHeading(
                              title: 'Went offline together',
                            ),
                            for (
                              var i = 0;
                              i < clusters.length;
                              i++
                            ) ...<Widget>[
                              _OutageClusterRow(
                                cluster: clusters[i],
                                unitLabel: unit,
                                now: widget.now,
                                onTap: () => _openCluster(clusters[i]),
                              ),
                              if (i < clusters.length - 1)
                                const ShiftHairlineDivider(
                                  indent: 76,
                                  endIndent: ShiftSpacing.side,
                                ),
                            ],
                            const SizedBox(height: 12),
                            if (oneByOne.isNotEmpty) ...<Widget>[
                              _SectionHeading(
                                title: 'One by one',
                                trailing:
                                    '${formatDeviceCount(oneByOne.length)} $unit',
                              ),
                              for (
                                var i = 0;
                                i < visibleOneByOne.length;
                                i++
                              ) ...<Widget>[
                                _OfflineGroupDeviceRow(
                                  device: visibleOneByOne[i],
                                  now: widget.now,
                                  onTap: () => _openDevice(visibleOneByOne[i]),
                                ),
                                if (i < visibleOneByOne.length - 1)
                                  const ShiftHairlineDivider(
                                    indent: 64,
                                    endIndent: ShiftSpacing.side,
                                  ),
                              ],
                              if (hiddenOneByOne > 0 ||
                                  (_expandedOneByOne && oneByOne.length > 20))
                                InkWell(
                                  key: const ValueKey<String>(
                                    'group_expand_one_by_one',
                                  ),
                                  onTap: () => setState(
                                    () =>
                                        _expandedOneByOne = !_expandedOneByOne,
                                  ),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: ShiftSpacing.side,
                                      vertical: 14,
                                    ),
                                    child: Row(
                                      children: <Widget>[
                                        Expanded(
                                          child: Text(
                                            _expandedOneByOne
                                                ? 'Show fewer $unit'
                                                : '${formatDeviceCount(hiddenOneByOne)} more $unit',
                                            style: ShiftTypography.heading
                                                .toTextStyle(
                                                  color: palette.colors.ink,
                                                  platform: palette.platform,
                                                )
                                                .copyWith(
                                                  fontSize: 16,
                                                  fontWeight: FontWeight.w600,
                                                ),
                                          ),
                                        ),
                                        Icon(
                                          _expandedOneByOne
                                              ? Icons.keyboard_arrow_up_rounded
                                              : Icons
                                                    .keyboard_arrow_down_rounded,
                                          size: 22,
                                          color: palette.colors.muted,
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                            ],
                          ],
                        ] else
                          ..._buildDeviceRows(cappedOnline),
                        if (!widget.isQuiet30d &&
                            stale30d.isNotEmpty) ...<Widget>[
                          const SizedBox(height: 10),
                          _QuietStaleRow(
                            count: stale30d.length,
                            expanded: _showQuiet30d,
                            onTap: () =>
                                setState(() => _showQuiet30d = !_showQuiet30d),
                          ),
                          if (_showQuiet30d)
                            ..._buildDeviceRows(
                              stale30d.take(maxVisibleDeviceRows).toList(),
                            ),
                        ],
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _buildDeviceRows(List<DeviceRecord> items) {
    return <Widget>[
      for (var i = 0; i < items.length; i++) ...<Widget>[
        DeviceRow(
          device: items[i],
          now: widget.now,
          onTap: () => _openDevice(items[i]),
        ),
        if (i < items.length - 1)
          const ShiftHairlineDivider(indent: 60, endIndent: ShiftSpacing.side),
      ],
    ];
  }
}

class _OutageCluster {
  const _OutageCluster({
    required this.timestamp,
    required this.devices,
    required this.networks,
  });

  final DateTime timestamp;
  final List<DeviceRecord> devices;
  final List<String> networks;
}

List<_OutageCluster> _clusterOutages(List<DeviceRecord> devices, DateTime now) {
  const windowMs = 5 * 60 * 1000;
  final buckets = <int, List<DeviceRecord>>{};
  for (final d in devices) {
    if (effectiveDevicePresence(d, now) != DevicePresence.offline) continue;
    final dt = d.availabilityChangedAt?.toUtc();
    if (dt == null) continue;
    final bucket = dt.millisecondsSinceEpoch ~/ windowMs;
    (buckets[bucket] ??= <DeviceRecord>[]).add(d);
  }

  final clusters = <_OutageCluster>[];
  for (final list in buckets.values) {
    if (list.length < 2) continue;
    list.sort(
      (a, b) => (b.availabilityChangedAt ?? now).compareTo(
        a.availabilityChangedAt ?? now,
      ),
    );
    final nets = <String, int>{};
    for (final d in list) {
      final net = networkPrefixFor(d.ip);
      nets[net] = (nets[net] ?? 0) + 1;
    }
    final sortedNets = nets.entries.toList(growable: false)
      ..sort((a, b) => b.value.compareTo(a.value));
    clusters.add(
      _OutageCluster(
        timestamp: list.first.availabilityChangedAt!.toUtc(),
        devices: List<DeviceRecord>.unmodifiable(list),
        networks: sortedNets.map((e) => e.key).toList(growable: false),
      ),
    );
  }
  clusters.sort((a, b) => b.timestamp.compareTo(a.timestamp));
  return clusters;
}

class _FilterDropdownPill extends StatelessWidget {
  const _FilterDropdownPill({
    super.key,
    required this.label,
    required this.active,
    required this.onTap,
  });

  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Material(
      color: active ? palette.colors.selected : palette.colors.subtle,
      borderRadius: BorderRadius.circular(999),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Container(
          height: 38,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(999),
            border: active
                ? Border.all(color: palette.colors.brand, width: 1)
                : null,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                label,
                style: ShiftTypography.label
                    .toTextStyle(
                      color: active ? palette.colors.brand : palette.colors.ink,
                      platform: palette.platform,
                    )
                    .copyWith(fontWeight: FontWeight.w500),
              ),
              const SizedBox(width: 4),
              Icon(
                Icons.keyboard_arrow_down_rounded,
                size: 18,
                color: active ? palette.colors.brand : palette.colors.muted,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SectionHeading extends StatelessWidget {
  const _SectionHeading({required this.title, this.trailing});

  final String title;
  final String? trailing;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        ShiftSpacing.side,
        10,
        ShiftSpacing.side,
        6,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.baseline,
        textBaseline: TextBaseline.alphabetic,
        children: <Widget>[
          Expanded(
            child: Text(
              title,
              style: ShiftTypography.narrow.section
                  .toTextStyle(
                    color: palette.colors.ink,
                    platform: palette.platform,
                  )
                  .copyWith(fontSize: 21, fontWeight: FontWeight.w700),
            ),
          ),
          if (trailing != null)
            Text(
              trailing!,
              style: ShiftTypography.detail.toTextStyle(
                color: palette.colors.muted,
                platform: palette.platform,
              ),
            ),
        ],
      ),
    );
  }
}

class _OutageClusterRow extends StatelessWidget {
  const _OutageClusterRow({
    required this.cluster,
    required this.unitLabel,
    required this.now,
    required this.onTap,
  });

  final _OutageCluster cluster;
  final String unitLabel;
  final DateTime now;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final time = _formatClockParts(cluster.timestamp, now);
    final netSummary = cluster.networks.isEmpty
        ? ''
        : cluster.networks.length == 1
        ? cluster.networks.first
        : '${cluster.networks.first} and ${cluster.networks.length - 1} more';

    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: ShiftSpacing.side,
          vertical: 12,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            SizedBox(
              width: 60,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    time.hhmm,
                    style: ShiftTypography.narrow.rowFigure
                        .toTextStyle(
                          color: palette.colors.ink,
                          platform: palette.platform,
                        )
                        .copyWith(fontSize: 16, fontWeight: FontWeight.w700),
                  ),
                  if (time.day != null)
                    Text(
                      time.day!,
                      style: ShiftTypography.caption.toTextStyle(
                        color: palette.colors.muted,
                        platform: palette.platform,
                      ),
                    ),
                ],
              ),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    '${formatDeviceCount(cluster.devices.length)} $unitLabel',
                    style: ShiftTypography.heading
                        .toTextStyle(
                          color: palette.colors.ink,
                          platform: palette.platform,
                        )
                        .copyWith(fontSize: 16, fontWeight: FontWeight.w600),
                  ),
                  if (netSummary.isNotEmpty)
                    Text(
                      netSummary,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ShiftTypography.detail.toTextStyle(
                        color: palette.colors.muted,
                        platform: palette.platform,
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Icon(
                Icons.chevron_right_rounded,
                size: 18,
                color: palette.colors.muted,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _OfflineGroupDeviceRow extends StatelessWidget {
  const _OfflineGroupDeviceRow({
    required this.device,
    required this.now,
    required this.onTap,
  });

  final DeviceRecord device;
  final DateTime now;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final presence = effectiveDevicePresence(device, now);
    final isOffline = presence == DevicePresence.offline;
    final changed = device.availabilityChangedAt?.toUtc();
    final durationLabel = changed != null
        ? _formatShortDuration(now.toUtc().difference(changed))
        : null;
    final noticedLabel = changed != null
        ? _formatClockParts(changed, now).inline
        : (isOffline ? 'Offline' : 'Unknown');

    return InkWell(
      key: ValueKey<String>('device_row_${device.uid}'),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: ShiftSpacing.side,
          vertical: 11,
        ),
        child: Row(
          children: <Widget>[
            SizedBox(
              width: 32,
              height: 32,
              child: Stack(
                clipBehavior: Clip.none,
                children: <Widget>[
                  DeviceIconWidget(
                    kind: device.deviceType,
                    size: 28,
                    muted: !isOffline,
                    badge: isOffline
                        ? DeviceBadgeStatus.none
                        : DeviceBadgeStatus.unknown,
                    semanticsLabel: device.kind.name,
                  ),
                  if (isOffline)
                    Positioned(
                      right: 0,
                      bottom: 0,
                      child: Container(
                        width: 14,
                        height: 14,
                        decoration: BoxDecoration(
                          color: palette.status.critical.fill,
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: palette.colors.canvas,
                            width: 1.6,
                          ),
                        ),
                        child: const Icon(
                          Icons.close_rounded,
                          size: 9,
                          color: Colors.white,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  MiddleEllipsisText(
                    device.displayName,
                    style: ShiftTypography.heading
                        .toTextStyle(
                          color: palette.colors.ink,
                          platform: palette.platform,
                        )
                        .copyWith(fontSize: 16, fontWeight: FontWeight.w600),
                  ),
                  if (device.ip != null && device.ip!.trim().isNotEmpty)
                    Text(
                      device.ip!.trim(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ShiftTypography.detail.toTextStyle(
                        color: palette.colors.muted,
                        platform: palette.platform,
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: <Widget>[
                if (durationLabel != null)
                  Text(
                    durationLabel,
                    style: ShiftTypography.narrow.rowFigure
                        .toTextStyle(
                          color: palette.colors.ink,
                          platform: palette.platform,
                        )
                        .copyWith(fontSize: 15, fontWeight: FontWeight.w700),
                  ),
                Text(
                  noticedLabel,
                  style: ShiftTypography.caption.toTextStyle(
                    color: palette.colors.muted,
                    platform: palette.platform,
                  ),
                ),
              ],
            ),
            const SizedBox(width: 4),
            Icon(
              Icons.chevron_right_rounded,
              size: 18,
              color: palette.colors.muted,
            ),
          ],
        ),
      ),
    );
  }
}

class _QuietStaleRow extends StatelessWidget {
  const _QuietStaleRow({
    required this.count,
    required this.expanded,
    required this.onTap,
  });

  final int count;
  final bool expanded;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return InkWell(
      key: const ValueKey<String>('quiet_not_seen_30d_row'),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: ShiftSpacing.side,
          vertical: 14,
        ),
        child: Row(
          children: <Widget>[
            Icon(
              Icons.history_rounded,
              size: 20,
              color: palette.status.unknown.foreground,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                '${formatDeviceCount(count)} more not seen for over 30 days',
                style: ShiftTypography.body.toTextStyle(
                  color: palette.status.unknown.foreground,
                  platform: palette.platform,
                ),
              ),
            ),
            Icon(
              expanded
                  ? Icons.expand_less_rounded
                  : Icons.chevron_right_rounded,
              size: 18,
              color: palette.status.unknown.foreground,
            ),
          ],
        ),
      ),
    );
  }
}

String _formatShortDuration(Duration duration) {
  final d = duration.isNegative ? Duration.zero : duration;
  if (d.inMinutes < 1) return 'just now';
  if (d.inMinutes < 60) return '${d.inMinutes} min';
  if (d.inHours < 24) {
    final mins = d.inMinutes % 60;
    return mins == 0 ? '${d.inHours} h' : '${d.inHours} h $mins min';
  }
  final hours = d.inHours % 24;
  return hours == 0 ? '${d.inDays} d' : '${d.inDays} d $hours h';
}

({String hhmm, String? day, String inline}) _formatClockParts(
  DateTime dt,
  DateTime now,
) {
  final utc = dt.toUtc();
  final ref = now.toUtc();
  final hhmm =
      '${utc.hour.toString().padLeft(2, '0')}:${utc.minute.toString().padLeft(2, '0')}';
  final today = DateTime.utc(ref.year, ref.month, ref.day);
  final target = DateTime.utc(utc.year, utc.month, utc.day);
  final diffDays = today.difference(target).inDays;
  if (diffDays == 0) {
    return (hhmm: hhmm, day: null, inline: 'noticed $hhmm');
  }
  if (diffDays == 1) {
    return (hhmm: hhmm, day: 'yesterday', inline: 'yesterday $hhmm');
  }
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
  final dayLabel = '${utc.day} ${months[utc.month - 1]}';
  return (hhmm: hhmm, day: dayLabel, inline: '$dayLabel $hhmm');
}
