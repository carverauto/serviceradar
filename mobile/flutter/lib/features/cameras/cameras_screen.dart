import 'dart:async';

import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/bootstrap.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/shift_chrome.dart';
import '../../widgets/shift_states.dart';
import 'camera_api.dart';
import 'camera_models.dart';
import 'camera_snapshot_queue.dart';

/// Shift Cameras inventory screen matching the approved `cameras-light.png`
/// composition (no Material AppBar).
class CamerasScreen extends StatefulWidget {
  const CamerasScreen({
    super.key,
    required this.api,
    required this.snapshotQueue,
    this.bootstrap,
    this.onOpenCamera,
    this.initialCameras,
    this.pageSize = 50,
  });

  final CameraApi api;
  final CameraSnapshotQueue snapshotQueue;
  final BootstrapInfo? bootstrap;
  final ValueChanged<CameraSource>? onOpenCamera;
  final List<CameraSource>? initialCameras;
  final int pageSize;

  @override
  State<CamerasScreen> createState() => _CamerasScreenState();
}

class _CamerasScreenState extends State<CamerasScreen> {
  final TextEditingController _searchController = TextEditingController();
  Timer? _debounce;

  List<CameraSource> _cameras = const [];
  String? _nextCursor;
  bool _loading = false;
  bool _loadingMore = false;
  String? _error;

  bool _isSingleColumn = false;
  String _search = '';
  String? _availabilityFilter; // null (all), 'available', 'unavailable'
  String? _vendorFilter;
  int _loadGeneration = 0;

  bool get _isCamerasFeatureBlocked {
    final bootstrap = widget.bootstrap;
    if (bootstrap == null) return false;
    final status = bootstrap.features[MobileFeatureId.cameras.wireName];
    if (status == null) return false;
    return !status.available;
  }

  String get _unavailableMessage {
    final reason = widget.bootstrap?.featureReason(MobileFeatureId.cameras);
    return switch (reason) {
      FeatureUnavailableReason.permissionRequired =>
        'You do not have permission to view cameras on this installation.',
      _ => 'Cameras are not available on this ServiceRadar installation.',
    };
  }

  bool get _hasActiveFilters =>
      _availabilityFilter != null || _vendorFilter != null;

  List<String> get _knownVendors {
    final vendors = <String>{};
    for (final cam in _cameras) {
      final vendor = cam.vendor?.trim();
      if (vendor != null && vendor.isNotEmpty) {
        vendors.add(vendor);
      }
    }
    if (_vendorFilter != null && _vendorFilter!.isNotEmpty) {
      vendors.add(_vendorFilter!);
    }
    final sorted = vendors.toList()..sort();
    return sorted;
  }

  @override
  void initState() {
    super.initState();
    if (widget.initialCameras != null) {
      _cameras = _sortCameras(widget.initialCameras!);
    } else if (!_isCamerasFeatureBlocked) {
      unawaited(_fetchFirstPage());
    }
  }

  @override
  void didUpdateWidget(covariant CamerasScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.api != widget.api ||
        oldWidget.bootstrap != widget.bootstrap) {
      if (_isCamerasFeatureBlocked) {
        _loadGeneration++;
        setState(() {
          _cameras = const [];
          _nextCursor = null;
          _loading = false;
          _error = null;
        });
      } else if (oldWidget.api != widget.api) {
        unawaited(_fetchFirstPage());
      }
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _fetchFirstPage({bool isRefresh = false}) async {
    if (_isCamerasFeatureBlocked) return;
    final gen = ++_loadGeneration;
    setState(() {
      _loading = true;
      _error = null;
      if (isRefresh) {
        _nextCursor = null;
      }
    });
    if (isRefresh) {
      widget.snapshotQueue.clear();
    }
    try {
      final page = await widget.api.listCameras(
        search: _search.isEmpty ? null : _search,
        availability: _availabilityFilter,
        vendor: _vendorFilter,
        limit: widget.pageSize,
      );
      if (!mounted || gen != _loadGeneration) return;
      setState(() {
        _cameras = _sortCameras(page.cameras);
        _nextCursor = page.nextCursor;
        _loading = false;
        _error = null;
      });
    } on CameraApiException catch (error) {
      if (!mounted || gen != _loadGeneration) return;
      setState(() {
        _loading = false;
        _error = error.userMessage;
      });
    } on Object {
      if (!mounted || gen != _loadGeneration) return;
      setState(() {
        _loading = false;
        _error = 'Could not load cameras right now.';
      });
    }
  }

  Future<void> _loadMore() async {
    final cursor = _nextCursor;
    if (cursor == null || cursor.isEmpty || _loadingMore || _loading) return;
    final gen = _loadGeneration;
    setState(() => _loadingMore = true);
    try {
      final page = await widget.api.listCameras(
        search: _search.isEmpty ? null : _search,
        availability: _availabilityFilter,
        vendor: _vendorFilter,
        cursor: cursor,
        limit: widget.pageSize,
      );
      if (!mounted || gen != _loadGeneration) return;
      final existingIds = {for (final c in _cameras) c.id};
      final merged = <CameraSource>[
        ..._cameras,
        for (final c in page.cameras)
          if (existingIds.add(c.id)) c,
      ];
      setState(() {
        _cameras = _sortCameras(merged);
        _nextCursor = page.nextCursor;
        _loadingMore = false;
      });
    } on Object {
      if (!mounted || gen != _loadGeneration) return;
      setState(() => _loadingMore = false);
    }
  }

  List<CameraSource> _sortCameras(List<CameraSource> items) {
    final copy = List<CameraSource>.from(items);
    copy.sort((a, b) {
      // Motion cameras first, then online cameras, then alphabetical.
      final aMotion = a.lastEventType?.trim().toLowerCase() == 'motion' ? 0 : 1;
      final bMotion = b.lastEventType?.trim().toLowerCase() == 'motion' ? 0 : 1;
      if (aMotion != bMotion) return aMotion.compareTo(bMotion);
      final aOnline = a.isOnline ? 0 : 1;
      final bOnline = b.isOnline ? 0 : 1;
      if (aOnline != bOnline) return aOnline.compareTo(bOnline);
      return a.effectiveName.toLowerCase().compareTo(
        b.effectiveName.toLowerCase(),
      );
    });
    return copy;
  }

  void _onSearchChanged(String raw) {
    _debounce?.cancel();
    final trimmed = raw.trim();
    if (trimmed == _search) return;
    _debounce = Timer(const Duration(milliseconds: 250), () {
      if (!mounted) return;
      _search = trimmed;
      unawaited(_fetchFirstPage());
    });
  }

  void _onSearchSubmitted(String raw) {
    _debounce?.cancel();
    final trimmed = raw.trim();
    if (trimmed == _search) return;
    _search = trimmed;
    unawaited(_fetchFirstPage());
  }

  Future<void> _openFilterSheet() async {
    final result = await showModalBottomSheet<_CameraFilterSelection>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: ShiftPalette.of(context).colors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(ShiftRadii.sheet),
        ),
      ),
      builder: (context) => _CameraFilterSheet(
        availability: _availabilityFilter,
        vendor: _vendorFilter,
        vendors: _knownVendors,
      ),
    );
    if (result == null || !mounted) return;
    if (result.availability == _availabilityFilter &&
        result.vendor == _vendorFilter) {
      return;
    }
    setState(() {
      _availabilityFilter = result.availability;
      _vendorFilter = result.vendor;
    });
    unawaited(_fetchFirstPage());
  }

  String _summarySubtitle() {
    if (_loading && _cameras.isEmpty) return 'Checking cameras...';
    final total = _cameras.length;
    if (total == 0) {
      return _search.isNotEmpty || _hasActiveFilters
          ? 'No cameras match the current filters.'
          : 'No cameras configured yet.';
    }
    final online = _cameras.where((c) => c.isOnline).length;
    if (online == total) {
      return total == 1
          ? '1 camera is online.'
          : 'All $total cameras are online.';
    }
    return '$online of $total are online.';
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final bottomPad = MediaQuery.paddingOf(context).bottom + 24;

    if (_isCamerasFeatureBlocked) {
      return Scaffold(
        backgroundColor: palette.colors.canvas,
        body: SafeArea(
          bottom: false,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              const ShiftPageHeader(title: 'Cameras'),
              Expanded(
                child: ShiftEmptyView(
                  icon: Icons.videocam_off_outlined,
                  title: 'Cameras unavailable',
                  message: _unavailableMessage,
                ),
              ),
            ],
          ),
        ),
      );
    }

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: SafeArea(
        bottom: false,
        child: RefreshIndicator(
          onRefresh: () => _fetchFirstPage(isRefresh: true),
          child: CustomScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            slivers: <Widget>[
              SliverToBoxAdapter(
                child: ShiftPageHeader(
                  title: 'Cameras',
                  padding: const EdgeInsets.fromLTRB(
                    ShiftSpacing.side,
                    ShiftSpacing.medium,
                    ShiftSpacing.side,
                    ShiftSpacing.xsmall,
                  ),
                  trailing: <Widget>[
                    ShiftCircleButton(
                      key: const ValueKey<String>('cameras_density_toggle'),
                      icon: _isSingleColumn
                          ? Icons.grid_view_rounded
                          : Icons.view_agenda_outlined,
                      tooltip: _isSingleColumn
                          ? 'Show two columns'
                          : 'Show one column',
                      onPressed: () =>
                          setState(() => _isSingleColumn = !_isSingleColumn),
                    ),
                    Stack(
                      clipBehavior: Clip.none,
                      children: <Widget>[
                        ShiftCircleButton(
                          key: const ValueKey<String>('cameras_filter_button'),
                          icon: Icons.tune_rounded,
                          tooltip: 'Filter cameras',
                          onPressed: _openFilterSheet,
                        ),
                        if (_hasActiveFilters)
                          Positioned(
                            right: 6,
                            top: 6,
                            child: Container(
                              width: 9,
                              height: 9,
                              decoration: BoxDecoration(
                                color: palette.colors.brandFill,
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: palette.colors.canvas,
                                  width: 1.5,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(
                    ShiftSpacing.side,
                    0,
                    ShiftSpacing.side,
                    ShiftSpacing.small,
                  ),
                  child: Text(
                    _summarySubtitle(),
                    style: ShiftTypography.detail.toTextStyle(
                      color: palette.colors.muted,
                      platform: palette.platform,
                    ),
                  ),
                ),
              ),
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(
                    ShiftSpacing.side,
                    0,
                    ShiftSpacing.side,
                    ShiftSpacing.medium,
                  ),
                  child: ShiftPillSearchField(
                    key: const ValueKey<String>('cameras_search_field'),
                    controller: _searchController,
                    hintText: 'Search cameras',
                    onChanged: _onSearchChanged,
                    onSubmitted: _onSearchSubmitted,
                    onClear: () {
                      _debounce?.cancel();
                      _search = '';
                      unawaited(_fetchFirstPage());
                    },
                  ),
                ),
              ),
              ..._buildContentSlivers(palette),
              SliverToBoxAdapter(child: SizedBox(height: bottomPad)),
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _buildContentSlivers(ShiftPalette palette) {
    if (_loading && _cameras.isEmpty) {
      return <Widget>[
        SliverToBoxAdapter(
          child: Column(
            children: <Widget>[
              AspectRatio(
                aspectRatio: 16 / 9,
                child: ShiftSkeleton.block(height: 220, borderRadius: 0),
              ),
              const SizedBox(height: ShiftSpacing.medium),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: AspectRatio(
                        aspectRatio: 16 / 9,
                        child: ShiftSkeleton.block(
                          height: 120,
                          borderRadius: 0,
                        ),
                      ),
                    ),
                    const SizedBox(width: 2),
                    Expanded(
                      child: AspectRatio(
                        aspectRatio: 16 / 9,
                        child: ShiftSkeleton.block(
                          height: 120,
                          borderRadius: 0,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ];
    }

    if (_error != null && _cameras.isEmpty) {
      return <Widget>[
        SliverFillRemaining(
          hasScrollBody: false,
          child: ShiftErrorView(
            title: 'Could not load cameras',
            message: _error!,
            onRetry: _fetchFirstPage,
          ),
        ),
      ];
    }

    if (_cameras.isEmpty) {
      return <Widget>[
        SliverFillRemaining(
          hasScrollBody: false,
          child: ShiftEmptyView(
            icon: Icons.videocam_outlined,
            title: _search.isNotEmpty || _hasActiveFilters
                ? 'No matching cameras'
                : 'No cameras configured yet',
            message: _search.isNotEmpty || _hasActiveFilters
                ? 'Try clearing your search or filters.'
                : 'Cameras added to this installation will appear here.',
            actionLabel: _hasActiveFilters || _search.isNotEmpty
                ? 'Clear filters'
                : null,
            onAction: _hasActiveFilters || _search.isNotEmpty
                ? () {
                    _searchController.clear();
                    _search = '';
                    setState(() {
                      _availabilityFilter = null;
                      _vendorFilter = null;
                    });
                    unawaited(_fetchFirstPage());
                  }
                : null,
          ),
        ),
      ];
    }

    final hero = _cameras.first;
    final rest = _cameras.sublist(1);

    final slivers = <Widget>[
      SliverToBoxAdapter(
        child: _CameraTile(
          key: ValueKey<String>('camera_tile_${hero.id}'),
          camera: hero,
          snapshotQueue: widget.snapshotQueue,
          isHero: true,
          onTap: () => widget.onOpenCamera?.call(hero),
        ),
      ),
    ];

    if (rest.isNotEmpty) {
      if (_isSingleColumn) {
        slivers.add(
          SliverPadding(
            padding: const EdgeInsets.only(top: ShiftSpacing.medium),
            sliver: SliverList.separated(
              itemCount: rest.length,
              separatorBuilder: (_, _) =>
                  const SizedBox(height: ShiftSpacing.medium),
              itemBuilder: (context, index) {
                final camera = rest[index];
                return _CameraTile(
                  key: ValueKey<String>('camera_tile_${camera.id}'),
                  camera: camera,
                  snapshotQueue: widget.snapshotQueue,
                  isHero: true,
                  onTap: () => widget.onOpenCamera?.call(camera),
                );
              },
            ),
          ),
        );
      } else {
        slivers.add(
          SliverPadding(
            padding: const EdgeInsets.only(top: ShiftSpacing.medium),
            sliver: SliverGrid.builder(
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 2,
                crossAxisSpacing: 2,
                mainAxisSpacing: 16,
                childAspectRatio: 16 / 13.5,
              ),
              itemCount: rest.length,
              itemBuilder: (context, index) {
                final camera = rest[index];
                return _CameraTile(
                  key: ValueKey<String>('camera_tile_${camera.id}'),
                  camera: camera,
                  snapshotQueue: widget.snapshotQueue,
                  isHero: false,
                  onTap: () => widget.onOpenCamera?.call(camera),
                );
              },
            ),
          ),
        );
      }
    }

    if (_nextCursor != null && _nextCursor!.isNotEmpty) {
      slivers.add(
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.all(ShiftSpacing.side),
            child: Center(
              child: OutlinedButton(
                onPressed: _loadingMore ? null : _loadMore,
                child: _loadingMore
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Text('Load more'),
              ),
            ),
          ),
        ),
      );
    }

    return slivers;
  }
}

class _CameraTile extends StatefulWidget {
  const _CameraTile({
    super.key,
    required this.camera,
    required this.snapshotQueue,
    required this.isHero,
    required this.onTap,
  });

  final CameraSource camera;
  final CameraSnapshotQueue snapshotQueue;
  final bool isHero;
  final VoidCallback onTap;

  @override
  State<_CameraTile> createState() => _CameraTileState();
}

class _CameraTileState extends State<_CameraTile> {
  CameraSnapshotResult? _result;
  bool _loading = true;
  Timer? _retryTimer;

  @override
  void initState() {
    super.initState();
    _loadSnapshot();
  }

  @override
  void didUpdateWidget(covariant _CameraTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.camera.id != widget.camera.id ||
        oldWidget.snapshotQueue != widget.snapshotQueue) {
      _retryTimer?.cancel();
      _loadSnapshot();
    }
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    super.dispose();
  }

  void _loadSnapshot({bool force = false}) {
    _retryTimer?.cancel();
    final cameraId = widget.camera.id;
    if (!force) {
      final cached = widget.snapshotQueue.cachedSnapshot(cameraId);
      if (cached != null) {
        _result = cached;
        _loading = false;
        return;
      }
    }
    _loading = true;
    widget.snapshotQueue.requestSnapshot(cameraId, force: force).then((res) {
      if (!mounted || widget.camera.id != cameraId) return;
      setState(() {
        _result = res;
        _loading = false;
      });
      if (res is CameraSnapshotNotAvailable && res.reason == 'pending') {
        final delay = res.retryAfter <= Duration.zero
            ? const Duration(seconds: 5)
            : res.retryAfter;
        _retryTimer = Timer(delay, () {
          if (!mounted || widget.camera.id != cameraId) return;
          _loadSnapshot(force: true);
        });
      }
    });
  }

  String _captureTimeLabel(DateTime? capturedAt) {
    if (capturedAt == null) return '';
    return DateFormat('HH:mm').format(capturedAt.toLocal());
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final camera = widget.camera;
    final stateLabel = camera.isRetired
        ? 'Removed'
        : camera.isOnline
        ? 'Live'
        : 'Offline';
    final dotColor = camera.isOnline
        ? palette.status.critical.fill
        : palette.colors.outline;
    final hasMotion = camera.lastEventType?.trim().toLowerCase() == 'motion';
    final siteOrVendor = camera.site?.trim().isNotEmpty == true
        ? camera.site!.trim()
        : (camera.vendor?.trim() ?? '');
    final capturedAt = _result is CameraSnapshotImage
        ? (_result! as CameraSnapshotImage).capturedAt
        : null;
    final captureLabel = _captureTimeLabel(capturedAt);
    final semantics = [
      camera.effectiveName,
      stateLabel,
      if (siteOrVendor.isNotEmpty) siteOrVendor,
      if (captureLabel.isNotEmpty) 'captured at $captureLabel',
      if (hasMotion) 'motion detected',
    ].join(', ');

    final horizontalPad = widget.isHero ? ShiftSpacing.side : 12.0;

    return Semantics(
      button: true,
      label: semantics,
      child: InkWell(
        onTap: widget.onTap,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            AspectRatio(
              aspectRatio: 16 / 9,
              child: _buildImageArea(palette, captureLabel),
            ),
            Padding(
              padding: EdgeInsets.fromLTRB(
                horizontalPad,
                widget.isHero ? 10 : 8,
                horizontalPad,
                widget.isHero ? 4 : 0,
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: <Widget>[
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(
                          camera.effectiveName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style:
                              (widget.isHero
                                      ? ShiftTypography.heading
                                      : ShiftTypography.label)
                                  .toTextStyle(
                                    color: palette.colors.ink,
                                    platform: palette.platform,
                                  )
                                  .copyWith(fontWeight: FontWeight.w700),
                        ),
                        const SizedBox(height: 2),
                        Row(
                          children: <Widget>[
                            _LiveStatusDot(
                              color: dotColor,
                              ring: camera.isOnline,
                            ),
                            const SizedBox(width: 5),
                            Flexible(
                              child: Text(
                                [
                                  stateLabel,
                                  if (siteOrVendor.isNotEmpty) siteOrVendor,
                                  if (!camera.isOnline &&
                                      captureLabel.isNotEmpty)
                                    captureLabel,
                                ].join(' '),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: ShiftTypography.caption.toTextStyle(
                                  color: palette.colors.muted,
                                  platform: palette.platform,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  if (hasMotion && widget.isHero) ...<Widget>[
                    const SizedBox(width: ShiftSpacing.small),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Icon(
                          Icons.directions_run_rounded,
                          size: 16,
                          color: palette.colors.ink,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          'Motion',
                          style: ShiftTypography.caption
                              .toTextStyle(
                                color: palette.colors.ink,
                                platform: palette.platform,
                              )
                              .copyWith(fontWeight: FontWeight.w600),
                        ),
                      ],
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

  Widget _buildImageArea(ShiftPalette palette, String captureLabel) {
    final disableAnim = MediaQuery.disableAnimationsOf(context);
    if (_loading) {
      return ShiftSkeleton.block(height: 160, borderRadius: 0);
    }

    final result = _result;
    if (result is CameraSnapshotImage) {
      return Stack(
        fit: StackFit.expand,
        children: <Widget>[
          ColoredBox(color: palette.colors.subtle),
          AnimatedOpacity(
            opacity: 1,
            duration: disableAnim
                ? Duration.zero
                : const Duration(milliseconds: 220),
            child: Image.memory(
              result.bytes,
              fit: BoxFit.cover,
              gaplessPlayback: true,
              errorBuilder: (_, _, _) => _placeholder(
                palette,
                Icons.broken_image_outlined,
                'Could not display snapshot',
              ),
            ),
          ),
          if (captureLabel.isNotEmpty)
            Positioned(
              right: 8,
              bottom: 8,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.62),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  captureLabel,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ),
        ],
      );
    }

    if (result is CameraSnapshotNotAvailable) {
      final label = switch (result.reason) {
        'pending' => 'Snapshot pending',
        'offline' || 'camera_offline' || 'unavailable' =>
          widget.camera.isOffline ? 'Camera offline' : 'No snapshot available',
        final other => other.replaceAll('_', ' '),
      };
      return _placeholder(palette, Icons.videocam_off_outlined, label);
    }

    if (result is CameraSnapshotRetired) {
      return _placeholder(palette, Icons.videocam_off_outlined, 'Removed');
    }

    final message = result is CameraSnapshotError
        ? result.message
        : 'No snapshot available';
    return _placeholder(palette, Icons.videocam_outlined, message);
  }

  Widget _placeholder(ShiftPalette palette, IconData icon, String label) {
    return ColoredBox(
      color: palette.colors.subtle,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(icon, size: 22, color: palette.colors.muted),
              const SizedBox(height: 6),
              Text(
                label,
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: ShiftTypography.caption.toTextStyle(
                  color: palette.colors.muted,
                  platform: palette.platform,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _LiveStatusDot extends StatelessWidget {
  const _LiveStatusDot({required this.color, required this.ring});

  final Color color;
  final bool ring;

  @override
  Widget build(BuildContext context) {
    if (!ring) {
      return Container(
        width: 8,
        height: 8,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      );
    }
    return Container(
      width: 10,
      height: 10,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(color: color, width: 1.5),
      ),
      alignment: Alignment.center,
      child: Container(
        width: 5,
        height: 5,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      ),
    );
  }
}

class _CameraFilterSelection {
  const _CameraFilterSelection({this.availability, this.vendor});

  final String? availability;
  final String? vendor;
}

class _CameraFilterSheet extends StatefulWidget {
  const _CameraFilterSheet({
    required this.availability,
    required this.vendor,
    required this.vendors,
  });

  final String? availability;
  final String? vendor;
  final List<String> vendors;

  @override
  State<_CameraFilterSheet> createState() => _CameraFilterSheetState();
}

class _CameraFilterSheetState extends State<_CameraFilterSheet> {
  String? _availability;
  String? _vendor;

  @override
  void initState() {
    super.initState();
    _availability = widget.availability;
    _vendor = widget.vendor;
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return SafeArea(
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          ShiftSpacing.side,
          0,
          ShiftSpacing.side,
          ShiftSpacing.large + MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text(
              'Filter cameras',
              style: ShiftTypography.narrow.sheetTitle.toTextStyle(
                color: palette.colors.ink,
                platform: palette.platform,
              ),
            ),
            const SizedBox(height: ShiftSpacing.medium),
            Text(
              'Availability',
              style: ShiftTypography.label.toTextStyle(
                color: palette.colors.muted,
                platform: palette.platform,
              ),
            ),
            const SizedBox(height: ShiftSpacing.small),
            Wrap(
              spacing: ShiftSpacing.small,
              runSpacing: ShiftSpacing.small,
              children: <Widget>[
                ChoiceChip(
                  label: const Text('All'),
                  selected: _availability == null,
                  onSelected: (_) => setState(() => _availability = null),
                ),
                ChoiceChip(
                  label: const Text('Online'),
                  selected: _availability == 'available',
                  onSelected: (_) =>
                      setState(() => _availability = 'available'),
                ),
                ChoiceChip(
                  label: const Text('Offline'),
                  selected: _availability == 'unavailable',
                  onSelected: (_) =>
                      setState(() => _availability = 'unavailable'),
                ),
              ],
            ),
            if (widget.vendors.isNotEmpty) ...<Widget>[
              const SizedBox(height: ShiftSpacing.medium),
              Text(
                'Vendor',
                style: ShiftTypography.label.toTextStyle(
                  color: palette.colors.muted,
                  platform: palette.platform,
                ),
              ),
              const SizedBox(height: ShiftSpacing.small),
              Wrap(
                spacing: ShiftSpacing.small,
                runSpacing: ShiftSpacing.small,
                children: <Widget>[
                  ChoiceChip(
                    label: const Text('All vendors'),
                    selected: _vendor == null,
                    onSelected: (_) => setState(() => _vendor = null),
                  ),
                  for (final vendor in widget.vendors)
                    ChoiceChip(
                      label: Text(vendor),
                      selected: _vendor == vendor,
                      onSelected: (_) => setState(() => _vendor = vendor),
                    ),
                ],
              ),
            ],
            const SizedBox(height: ShiftSpacing.large),
            Row(
              children: <Widget>[
                Expanded(
                  child: OutlinedButton(
                    onPressed: () =>
                        Navigator.of(context)
                            .pop(const _CameraFilterSelection()),
                    child: const Text('Clear'),
                  ),
                ),
                const SizedBox(width: ShiftSpacing.betweenButtons),
                Expanded(
                  child: FilledButton(
                    onPressed: () => Navigator.of(context).pop(
                      _CameraFilterSelection(
                        availability: _availability,
                        vendor: _vendor,
                      ),
                    ),
                    child: const Text('Apply'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
