import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/bootstrap.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/shift_chrome.dart';
import '../../widgets/shift_rows.dart';
import '../../widgets/shift_states.dart';
import 'camera_api.dart';
import 'camera_detection_overlay.dart';
import 'camera_models.dart';
import 'camera_recordings_timeline.dart';
import 'camera_snapshot_queue.dart';

enum _CamerasViewMode { cameras, videoSearch }

/// Shift Cameras inventory screen supporting both small fleets (`<= 25` hero +
/// photo grid) and large fleets (`> 25` Shift scale overview with true server
/// counts, pinned cameras, recent motion, and worst-first grouped drill-in).
/// Also provides fleet-wide natural-language semantic video search.
class CamerasScreen extends StatefulWidget {
  const CamerasScreen({
    super.key,
    required this.api,
    required this.snapshotQueue,
    this.bootstrap,
    this.onOpenCamera,
    this.onOpenSearchHit,
    this.initialCameras,
    this.initialFleet,
    this.initialStarredIds,
    this.loadStarredIds,
    this.onToggleStar,
    this.pageSize = 50,
    this.now,
  });

  final CameraApi api;
  final CameraSnapshotQueue snapshotQueue;
  final BootstrapInfo? bootstrap;
  final ValueChanged<CameraSource>? onOpenCamera;
  final ValueChanged<CameraSemanticSearchHit>? onOpenSearchHit;
  final List<CameraSource>? initialCameras;
  final CameraFleetSnapshot? initialFleet;
  final Set<String>? initialStarredIds;
  final Future<Set<String>> Function()? loadStarredIds;
  final Future<Set<String>> Function(String cameraId)? onToggleStar;
  final int pageSize;
  final DateTime? now;

  @override
  State<CamerasScreen> createState() => _CamerasScreenState();
}

class _CamerasScreenState extends State<CamerasScreen> {
  static const Duration _fleetCacheTtl = Duration(seconds: 60);

  final TextEditingController _searchController = TextEditingController();
  final TextEditingController _semanticSearchController =
      TextEditingController();
  Timer? _debounce;

  _CamerasViewMode _viewMode = _CamerasViewMode.cameras;
  String? _semanticObjectClass;
  String _semanticRange = '24h';
  List<CameraSemanticSearchHit> _semanticResults = const [];
  bool _semanticLoading = false;
  bool _semanticExecuted = false;
  bool _semanticUnavailable = false;
  String? _semanticError;
  int _semanticGeneration = 0;

  CameraFleetSnapshot? _fleet;
  ValueListenable<CameraFleetSnapshot?>? _fleetListenable;
  CameraGroupBy _groupBy = CameraGroupBy.region;
  bool _loadingFleet = false;
  bool _refreshingFleet = false;
  String? _fleetError;
  String? _staleError;

  // Small-fleet & active-search/filter state.
  List<CameraSource> _cameras = const [];
  String? _nextCursor;
  bool _loading = false;
  bool _loadingMore = false;
  String? _error;

  // Pinned/starred cameras.
  Set<String> _starredIds = const <String>{};
  final Map<String, CameraSource> _knownCameras = <String, CameraSource>{};
  bool _loadingStarred = false;

  bool _isSingleColumn = false;
  String _search = '';
  String? _availabilityFilter; // null (all), 'available', 'unavailable'
  String? _vendorFilter;
  int _loadGeneration = 0;

  DateTime get _now => widget.now ?? DateTime.now();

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

  bool get _hasActiveQuery => _search.isNotEmpty || _hasActiveFilters;

  bool get _isLargeFleetMode =>
      widget.initialCameras == null &&
      _fleet != null &&
      !_fleet!.isSmallFleet &&
      !_hasActiveQuery;

  bool get _canStar =>
      widget.onToggleStar != null || widget.initialStarredIds != null;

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
    if (widget.initialStarredIds != null) {
      _starredIds = Set<String>.of(widget.initialStarredIds!);
    }
    _attachFleetListenable(widget.api);
    if (widget.initialCameras != null) {
      final sorted = _sortCameras(widget.initialCameras!);
      _cameras = sorted;
      _indexCameras(sorted);
      _fleet = CameraFleetSnapshot.fromCameras(sorted, asOf: _now);
    } else if (widget.initialFleet != null) {
      _applyFleet(widget.initialFleet!);
    } else if (!_isCamerasFeatureBlocked) {
      _initFromCacheOrLoad(widget.api);
    }

    if (widget.loadStarredIds != null && widget.initialStarredIds == null) {
      unawaited(_refreshStarredIds());
    } else if (_starredIds.isNotEmpty) {
      unawaited(_resolveMissingStarredCameras());
    }
  }

  void _attachFleetListenable(CameraApi api) {
    final next = api.fleetListenable;
    if (identical(_fleetListenable, next)) return;
    _fleetListenable?.removeListener(_onFleetListenableChanged);
    _fleetListenable = next;
    _fleetListenable?.addListener(_onFleetListenableChanged);
  }

  void _onFleetListenableChanged() {
    if (!mounted || _isCamerasFeatureBlocked || widget.initialCameras != null) {
      return;
    }
    final next = _fleetListenable?.value;
    if (next == null) {
      if (_fleet == null) return;
      setState(() {
        _fleet = null;
        _knownCameras.clear();
        _cameras = const [];
        _nextCursor = null;
        _staleError = null;
      });
      unawaited(_loadFleet());
      return;
    }
    if (identical(next, _fleet)) return;
    setState(() {
      _applyFleet(next);
      _loadingFleet = false;
      _refreshingFleet = false;
      _fleetError = null;
      _staleError = null;
      if (!_hasActiveQuery) {
        _loading = false;
        _error = null;
      }
    });
    unawaited(_resolveMissingStarredCameras());
  }

  void _initFromCacheOrLoad(CameraApi api) {
    final cached = api.cachedFleet;
    if (cached != null) {
      _applyFleet(cached);
      _refreshIfStale(api);
    } else if (api.loadDiskCache != null) {
      unawaited(_hydrateAndLoad(api));
    } else {
      unawaited(_loadFleet());
    }
  }

  void _refreshIfStale(CameraApi api) {
    final cachedAt = api.cachedFleetAt;
    final age = cachedAt == null
        ? null
        : _now.toUtc().difference(cachedAt.toUtc());
    final isFresh = age != null && !age.isNegative && age < _fleetCacheTtl;
    if (!isFresh) {
      unawaited(_loadFleet(silent: true));
    }
  }

  Future<void> _hydrateAndLoad(CameraApi api) async {
    final gen = ++_loadGeneration;
    await api.hydrateFleetFromDisk();
    if (!mounted || gen != _loadGeneration || _isCamerasFeatureBlocked) return;
    final hydrated = api.cachedFleet;
    if (_fleet == null && hydrated != null) {
      setState(() {
        _applyFleet(hydrated);
        _loadingFleet = false;
        _loading = false;
        _fleetError = null;
        _error = null;
      });
      unawaited(_resolveMissingStarredCameras());
    }
    if (_fleet == null) {
      unawaited(_loadFleet());
    } else {
      _refreshIfStale(api);
    }
  }

  @override
  void didUpdateWidget(covariant CamerasScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.initialStarredIds != null &&
        widget.initialStarredIds != oldWidget.initialStarredIds) {
      setState(() => _starredIds = Set<String>.of(widget.initialStarredIds!));
      unawaited(_resolveMissingStarredCameras());
    }
    if (oldWidget.api != widget.api ||
        oldWidget.bootstrap != widget.bootstrap) {
      _attachFleetListenable(widget.api);
      if (_isCamerasFeatureBlocked) {
        _loadGeneration++;
        setState(() {
          _fleet = null;
          _cameras = const [];
          _nextCursor = null;
          _loading = false;
          _loadingFleet = false;
          _refreshingFleet = false;
          _error = null;
          _fleetError = null;
          _staleError = null;
        });
      } else if (oldWidget.api != widget.api && widget.initialCameras == null) {
        final cached = widget.api.cachedFleet;
        if (cached != null) {
          setState(() => _applyFleet(cached));
          _refreshIfStale(widget.api);
        } else if (widget.api.loadDiskCache != null) {
          unawaited(_hydrateAndLoad(widget.api));
        } else {
          unawaited(_loadFleet());
        }
      }
    }
  }

  @override
  void dispose() {
    _fleetListenable?.removeListener(_onFleetListenableChanged);
    _debounce?.cancel();
    _searchController.dispose();
    _semanticSearchController.dispose();
    super.dispose();
  }

  static const List<({String wire, String label, Duration duration})>
  _semanticTimeRanges = [
    (wire: '1h', label: '1h', duration: Duration(hours: 1)),
    (wire: '6h', label: '6h', duration: Duration(hours: 6)),
    (wire: '24h', label: '24h', duration: Duration(hours: 24)),
    (wire: '7d', label: '7d', duration: Duration(days: 7)),
    (wire: '30d', label: '30d', duration: Duration(days: 30)),
  ];

  Duration _semanticDurationFor(String wire) {
    for (final range in _semanticTimeRanges) {
      if (range.wire == wire) return range.duration;
    }
    return const Duration(hours: 24);
  }

  Future<void> _runFleetSemanticSearch() async {
    final query = _semanticSearchController.text.trim();
    if (query.isEmpty) {
      _clearFleetSemanticSearch();
      return;
    }
    final gen = ++_semanticGeneration;
    final to = _now.toUtc();
    final from = to.subtract(_semanticDurationFor(_semanticRange));
    setState(() {
      _semanticLoading = true;
      _semanticExecuted = true;
      _semanticUnavailable = false;
      _semanticError = null;
    });
    try {
      final result = await widget.api.searchClips(
        query: query,
        objectClass: _semanticObjectClass,
        fromUs: from.microsecondsSinceEpoch,
        toUs: to.microsecondsSinceEpoch,
        limit: 20,
      );
      if (!mounted || gen != _semanticGeneration) return;
      setState(() {
        _semanticResults = result.results;
        _semanticLoading = false;
        _semanticExecuted = true;
        _semanticUnavailable = false;
        _semanticError = null;
      });
    } on CameraApiException catch (error) {
      if (!mounted || gen != _semanticGeneration) return;
      final unavailable =
          error.statusCode == 503 ||
          error.code == 'search_unavailable' ||
          error.code == 'search_embedder_unavailable' ||
          error.code == 'semantic_search_unavailable';
      setState(() {
        _semanticResults = const [];
        _semanticLoading = false;
        _semanticExecuted = true;
        _semanticUnavailable = unavailable;
        _semanticError = error.userMessage;
      });
    } on Object {
      if (!mounted || gen != _semanticGeneration) return;
      setState(() {
        _semanticResults = const [];
        _semanticLoading = false;
        _semanticExecuted = true;
        _semanticUnavailable = false;
        _semanticError = 'Search could not be completed. Please try again.';
      });
    }
  }

  void _clearFleetSemanticSearch() {
    _semanticGeneration++;
    _semanticSearchController.clear();
    setState(() {
      _semanticResults = const [];
      _semanticLoading = false;
      _semanticExecuted = false;
      _semanticUnavailable = false;
      _semanticError = null;
    });
  }

  void _handleOpenSearchHit(CameraSemanticSearchHit hit) {
    final handler = widget.onOpenSearchHit;
    if (handler != null) {
      handler(hit);
      return;
    }
    final openCamera = widget.onOpenCamera;
    if (openCamera == null) return;
    final cam =
        _knownCameras[hit.cameraSourceId] ??
        CameraSource(
          id: hit.cameraSourceId,
          displayName: hit.cameraDisplayName,
          deviceUid: hit.deviceUid,
          lifecycleState: hit.cameraRetiredAt != null ? 'retired' : null,
        );
    openCamera(cam);
  }

  void _indexCameras(Iterable<CameraSource> items) {
    for (final cam in items) {
      if (cam.id.isNotEmpty) _knownCameras[cam.id] = cam;
    }
  }

  void _applyFleet(CameraFleetSnapshot snapshot) {
    _fleet = snapshot;
    _indexCameras(snapshot.recentMotion);
    _indexCameras(snapshot.sampleCameras);
    if (snapshot.isSmallFleet && !_hasActiveQuery) {
      _cameras = _sortCameras(snapshot.sampleCameras);
      _nextCursor = null;
    }
  }

  Future<void> _refreshStarredIds() async {
    final loader = widget.loadStarredIds;
    if (loader == null) return;
    try {
      final loaded = await loader();
      if (!mounted) return;
      setState(() => _starredIds = Set<String>.of(loaded));
      await _resolveMissingStarredCameras();
    } on Object {
      // Non-fatal: pinned strip stays empty if storage cannot be read.
    }
  }

  Future<void> _resolveMissingStarredCameras() async {
    if (_starredIds.isEmpty || _isCamerasFeatureBlocked) return;
    final missing = _starredIds
        .where((id) => !_knownCameras.containsKey(id))
        .toSet();
    if (missing.isEmpty || _loadingStarred) return;
    _loadingStarred = true;
    try {
      final fetched = await widget.api.fetchCamerasByIds(missing);
      if (!mounted) return;
      if (fetched.isNotEmpty) {
        setState(() => _indexCameras(fetched));
      }
    } on Object {
      // Best-effort hydration for pinned cameras strip.
    } finally {
      _loadingStarred = false;
    }
  }

  Future<void> _toggleStar(CameraSource camera) async {
    final previous = Set<String>.of(_starredIds);
    final next = Set<String>.of(_starredIds);
    if (!next.remove(camera.id)) {
      next.add(camera.id);
    }
    _knownCameras[camera.id] = camera;
    setState(() => _starredIds = next);
    final callback = widget.onToggleStar;
    if (callback == null) return;
    try {
      final persisted = await callback(camera.id);
      if (!mounted) return;
      setState(() => _starredIds = Set<String>.of(persisted));
    } on Object {
      if (!mounted) return;
      setState(() => _starredIds = previous);
    }
  }

  Future<void> _loadFleet({bool silent = false, bool isRefresh = false}) async {
    if (_isCamerasFeatureBlocked) return;
    final gen = ++_loadGeneration;
    final hasCached = silent && _fleet != null;
    setState(() {
      if (hasCached) {
        _refreshingFleet = true;
        _staleError = null;
      } else {
        _loadingFleet = true;
        _loading = true;
        _fleetError = null;
        _error = null;
        _staleError = null;
      }
    });
    if (isRefresh) {
      widget.snapshotQueue.clear();
    }
    try {
      final snapshot = await widget.api.loadCameraFleetSummary();
      if (!mounted || gen != _loadGeneration) return;
      setState(() {
        _applyFleet(snapshot);
        _loadingFleet = false;
        _refreshingFleet = false;
        _loading = false;
        _fleetError = null;
        _error = null;
        _staleError = null;
      });
      unawaited(_resolveMissingStarredCameras());
    } on CameraApiException catch (error) {
      if (!mounted || gen != _loadGeneration) return;
      setState(() {
        _loadingFleet = false;
        _refreshingFleet = false;
        _loading = false;
        if (hasCached) {
          _staleError = error.userMessage;
        } else {
          _fleetError = error.userMessage;
          _error = error.userMessage;
        }
      });
    } on Object {
      if (!mounted || gen != _loadGeneration) return;
      const msg = 'Could not load cameras right now.';
      setState(() {
        _loadingFleet = false;
        _refreshingFleet = false;
        _loading = false;
        if (hasCached) {
          _staleError = msg;
        } else {
          _fleetError = msg;
          _error = msg;
        }
      });
    }
  }

  Future<void> _fetchFirstPage({bool isRefresh = false}) async {
    if (_isCamerasFeatureBlocked) return;
    final gen = ++_loadGeneration;
    setState(() {
      _loading = true;
      _loadingMore = false;
      _error = null;
      _nextCursor = null;
      if (!isRefresh) _cameras = const <CameraSource>[];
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
      _indexCameras(page.cameras);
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
      _indexCameras(page.cameras);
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

  void _showFleetSample() {
    _loadGeneration++;
    setState(() {
      _cameras = _sortCameras(_fleet!.sampleCameras);
      _nextCursor = null;
      _loading = false;
      _loadingMore = false;
      _error = null;
    });
  }

  void _onSearchChanged(String raw) {
    _debounce?.cancel();
    final trimmed = raw.trim();
    if (trimmed == _search) return;
    _debounce = Timer(const Duration(milliseconds: 250), () {
      if (!mounted) return;
      setState(() => _search = trimmed);
      if (trimmed.isEmpty && _fleet != null && !_hasActiveFilters) {
        if (_fleet!.isSmallFleet) {
          _showFleetSample();
        }
        return;
      }
      unawaited(_fetchFirstPage());
    });
  }

  void _onSearchSubmitted(String raw) {
    _debounce?.cancel();
    final trimmed = raw.trim();
    if (trimmed == _search) return;
    setState(() => _search = trimmed);
    if (trimmed.isEmpty && _fleet != null && !_hasActiveFilters) {
      if (_fleet!.isSmallFleet) {
        _showFleetSample();
      }
      return;
    }
    unawaited(_fetchFirstPage());
  }

  void _clearSearch() {
    _debounce?.cancel();
    _searchController.clear();
    setState(() => _search = '');
    if (_fleet != null && !_hasActiveFilters) {
      if (_fleet!.isSmallFleet) {
        _showFleetSample();
      }
      return;
    }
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

  void _openGroupGrid({
    required String title,
    CameraGroupBy? groupBy,
    String? rawKey,
    int? onlineCount,
    int? offlineCount,
    String initialAvailability = 'available',
  }) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => _CameraGroupGridScreen(
          title: title,
          api: widget.api,
          snapshotQueue: widget.snapshotQueue,
          groupBy: groupBy,
          rawKey: rawKey,
          onlineCount: onlineCount,
          offlineCount: offlineCount,
          initialAvailability: initialAvailability,
          starredIds: _starredIds,
          onToggleStar: _canStar ? _toggleStar : null,
          onOpenCamera: widget.onOpenCamera,
          pageSize: widget.pageSize,
        ),
      ),
    );
  }

  String _summarySubtitle() {
    if ((_loading || _loadingFleet) && _cameras.isEmpty) {
      return 'Checking cameras...';
    }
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

  List<CameraSource> get _pinnedCameras {
    final items = <CameraSource>[];
    for (final id in _starredIds) {
      final cam = _knownCameras[id];
      if (cam != null) items.add(cam);
    }
    items.sort(
      (a, b) => a.effectiveName.toLowerCase().compareTo(
        b.effectiveName.toLowerCase(),
      ),
    );
    return items;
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

    final isVideoSearch = _viewMode == _CamerasViewMode.videoSearch;
    final showSmallControls = !isVideoSearch && !_isLargeFleetMode;

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: SafeArea(
        bottom: false,
        child: RefreshIndicator(
          onRefresh: () => isVideoSearch
              ? _runFleetSemanticSearch()
              : _hasActiveQuery
              ? _fetchFirstPage(isRefresh: true)
              : _loadFleet(silent: _fleet != null, isRefresh: true),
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
                  trailing: showSmallControls
                      ? <Widget>[
                          ShiftCircleButton(
                            key: const ValueKey<String>(
                              'cameras_density_toggle',
                            ),
                            icon: _isSingleColumn
                                ? Icons.grid_view_rounded
                                : Icons.view_agenda_outlined,
                            tooltip: _isSingleColumn
                                ? 'Show two columns'
                                : 'Show one column',
                            onPressed: () => setState(
                              () => _isSingleColumn = !_isSingleColumn,
                            ),
                          ),
                          Stack(
                            clipBehavior: Clip.none,
                            children: <Widget>[
                              ShiftCircleButton(
                                key: const ValueKey<String>(
                                  'cameras_filter_button',
                                ),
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
                        ]
                      : const <Widget>[],
                ),
              ),
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(
                    ShiftSpacing.side,
                    ShiftSpacing.xsmall,
                    ShiftSpacing.side,
                    ShiftSpacing.small,
                  ),
                  child: _CamerasModeSwitcher(
                    mode: _viewMode,
                    onChanged: (next) => setState(() => _viewMode = next),
                  ),
                ),
              ),
              if (isVideoSearch)
                ..._buildVideoSearchSlivers(palette)
              else ...<Widget>[
                if (showSmallControls)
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
                      onClear: _clearSearch,
                    ),
                  ),
                ),
                if (_refreshingFleet)
                  SliverToBoxAdapter(
                    child: LinearProgressIndicator(
                      key: const ValueKey<String>(
                        'cameras_refreshing_indicator',
                      ),
                      minHeight: 2,
                      backgroundColor: palette.colors.line,
                      color: palette.colors.brand,
                    ),
                  ),
                if (_staleError != null && _fleet != null && _search.isEmpty)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(
                        ShiftSpacing.side,
                        0,
                        ShiftSpacing.side,
                        ShiftSpacing.small,
                      ),
                      child: Text(
                        'Showing cached data · $_staleError',
                        style: ShiftTypography.caption.toTextStyle(
                          color: palette.colors.muted,
                          platform: palette.platform,
                        ),
                      ),
                    ),
                  ),
                ...(_isLargeFleetMode
                    ? _buildLargeFleetSlivers(palette, _fleet!)
                    : _buildGridContentSlivers(palette)),
              ],
              SliverToBoxAdapter(child: SizedBox(height: bottomPad)),
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _buildVideoSearchSlivers(ShiftPalette palette) {
    final hasInput =
        _semanticExecuted || _semanticSearchController.text.trim().isNotEmpty;
    return <Widget>[
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            ShiftSpacing.side,
            0,
            ShiftSpacing.side,
            ShiftSpacing.small,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(
                'Search recorded clips across all cameras.',
                style: ShiftTypography.detail.toTextStyle(
                  color: palette.colors.muted,
                  platform: palette.platform,
                ),
              ),
              const SizedBox(height: ShiftSpacing.small),
              Row(
                children: <Widget>[
                  Expanded(
                    child: SizedBox(
                      height: 44,
                      child: TextField(
                        key: const ValueKey<String>(
                          'cameras_fleet_semantic_input',
                        ),
                        controller: _semanticSearchController,
                        textInputAction: TextInputAction.search,
                        onChanged: (_) => setState(() {}),
                        onSubmitted: (_) =>
                            unawaited(_runFleetSemanticSearch()),
                        style: ShiftTypography.detail.toTextStyle(
                          color: palette.colors.ink,
                          platform: palette.platform,
                        ),
                        decoration: InputDecoration(
                          hintText:
                              'e.g. person in red jacket, white van near gate',
                          hintStyle: ShiftTypography.caption.toTextStyle(
                            color: palette.colors.muted,
                            platform: palette.platform,
                          ),
                          prefixIcon: Icon(
                            Icons.auto_awesome_rounded,
                            size: 18,
                            color: palette.colors.muted,
                          ),
                          suffixIcon: hasInput
                              ? IconButton(
                                  key: const ValueKey<String>(
                                    'cameras_fleet_semantic_clear',
                                  ),
                                  tooltip: 'Clear search',
                                  icon: Icon(
                                    Icons.close_rounded,
                                    size: 18,
                                    color: palette.colors.muted,
                                  ),
                                  onPressed: _clearFleetSemanticSearch,
                                )
                              : null,
                          filled: true,
                          fillColor: palette.colors.subtle,
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 10,
                          ),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(999),
                            borderSide: BorderSide.none,
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  SizedBox(
                    height: 44,
                    child: FilledButton(
                      key: const ValueKey<String>(
                        'cameras_fleet_semantic_submit',
                      ),
                      onPressed: _semanticLoading
                          ? null
                          : () => unawaited(_runFleetSemanticSearch()),
                      style: FilledButton.styleFrom(
                        backgroundColor: palette.colors.ink,
                        foregroundColor: palette.colors.surface,
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        shape: const StadiumBorder(),
                      ),
                      child: const Text('Search'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: ShiftSpacing.small),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: <Widget>[
                    for (final option
                        in cameraSemanticSubjectOptions) ...<Widget>[
                      _FleetSearchChip(
                        key: ValueKey<String>(
                          'cameras_semantic_subject_${option.wire ?? 'all'}',
                        ),
                        label: option.wire == null
                            ? 'All subjects'
                            : option.label,
                        selected: _semanticObjectClass == option.wire,
                        onTap: () {
                          setState(() => _semanticObjectClass = option.wire);
                          if (_semanticExecuted &&
                              _semanticSearchController.text
                                  .trim()
                                  .isNotEmpty) {
                            unawaited(_runFleetSemanticSearch());
                          }
                        },
                      ),
                      const SizedBox(width: 6),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 6),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: <Widget>[
                    for (final range in _semanticTimeRanges) ...<Widget>[
                      _FleetSearchChip(
                        key: ValueKey<String>(
                          'cameras_semantic_range_${range.wire}',
                        ),
                        label: range.label,
                        selected: _semanticRange == range.wire,
                        onTap: () {
                          setState(() => _semanticRange = range.wire);
                          if (_semanticExecuted &&
                              _semanticSearchController.text
                                  .trim()
                                  .isNotEmpty) {
                            unawaited(_runFleetSemanticSearch());
                          }
                        },
                      ),
                      const SizedBox(width: 6),
                    ],
                  ],
                ),
              ),
              if (_semanticLoading)
                const Padding(
                  padding: EdgeInsets.only(top: ShiftSpacing.small),
                  child: LinearProgressIndicator(minHeight: 2),
                ),
            ],
          ),
        ),
      ),
      if (_semanticLoading && _semanticResults.isEmpty)
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
          sliver: SliverList.list(
            children: <Widget>[
              for (var i = 0; i < 3; i++) ...<Widget>[
                ShiftSkeleton.block(height: 82, borderRadius: ShiftRadii.small),
                const SizedBox(height: ShiftSpacing.small),
              ],
            ],
          ),
        )
      else if (_semanticUnavailable)
        const SliverFillRemaining(
          hasScrollBody: false,
          child: ShiftEmptyView(
            icon: Icons.cloud_off_outlined,
            title: 'Visual search workers unavailable',
            message: 'Semantic clip search is temporarily offline. Cameras and recordings remain available.',
          ),
        )
      else if (_semanticError != null)
        SliverFillRemaining(
          hasScrollBody: false,
          child: ShiftErrorView(
            title: 'Search failed',
            message: _semanticError!,
            onRetry: () => unawaited(_runFleetSemanticSearch()),
          ),
        )
      else if (!_semanticExecuted)
        const SliverFillRemaining(
          hasScrollBody: false,
          child: ShiftEmptyView(
            icon: Icons.image_search_rounded,
            title: 'Search across your cameras',
            message: 'Describe a person, vehicle, color, or scene to find matching recorded clips.',
          ),
        )
      else if (_semanticResults.isEmpty)
        const SliverFillRemaining(
          hasScrollBody: false,
          child: ShiftEmptyView(
            icon: Icons.search_off_rounded,
            title: 'No matching clips found',
            message: 'Try broadening the description, subject filter, or time range.',
          ),
        )
      else ...<Widget>[
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
              ShiftSpacing.side,
              0,
              ShiftSpacing.side,
              ShiftSpacing.small,
            ),
            child: Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                Text(
                  _semanticResults.length == 1
                      ? '1 matching clip'
                      : '${_semanticResults.length} matching clips',
                  style: ShiftTypography.label
                      .toTextStyle(
                        color: palette.colors.ink,
                        platform: palette.platform,
                      )
                      .copyWith(fontWeight: FontWeight.w700),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: palette.colors.subtle,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    'Last $_semanticRange',
                    style: ShiftTypography.caption.toTextStyle(
                      color: palette.colors.muted,
                      platform: palette.platform,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
          sliver: SliverList.separated(
            itemCount: _semanticResults.length,
            separatorBuilder: (_, _) =>
                const SizedBox(height: ShiftSpacing.small),
            itemBuilder: (context, index) {
              final hit = _semanticResults[index];
              return _FleetSemanticHitCard(
                key: ValueKey<String>('cameras_fleet_semantic_hit_$index'),
                hit: hit,
                snapshotQueue: widget.snapshotQueue,
                onTap: () => _handleOpenSearchHit(hit),
              );
            },
          ),
        ),
      ],
    ];
  }

  List<Widget> _buildLargeFleetSlivers(
    ShiftPalette palette,
    CameraFleetSnapshot fleet,
  ) {
    final pinned = _pinnedCameras;
    final motion = fleet.recentMotion.take(kMaxRecentMotionCameras).toList();
    final groups = fleet.groups[_groupBy] ?? const <CameraGroupSummary>[];

    return <Widget>[
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            ShiftSpacing.side,
            ShiftSpacing.xsmall,
            ShiftSpacing.side,
            ShiftSpacing.small,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                fleet.primaryHeadline,
                key: const ValueKey<String>('cameras_headline'),
                style: ShiftTypography.narrow.verdict
                    .toTextStyle(
                      color: palette.colors.ink,
                      platform: palette.platform,
                    )
                    .copyWith(fontSize: 36, height: 1.05),
              ),
              const SizedBox(height: 4),
              Text(
                fleet.subtitle,
                style: ShiftTypography.detail.toTextStyle(
                  color: palette.colors.muted,
                  platform: palette.platform,
                ),
              ),
            ],
          ),
        ),
      ),
      if (fleet.offlineCount > 0) ...<Widget>[
        SliverToBoxAdapter(
          child: ShiftRow(
            key: const ValueKey<String>('cameras_quick_offline'),
            title: 'Offline',
            value: formatCameraCount(fleet.offlineCount),
            leading: _LiveStatusDot(
              color: palette.status.critical.fill,
              ring: false,
            ),
            trailing: ShiftTrailing.chevron,
            onTap: () => _openGroupGrid(
              title: 'Offline cameras',
              offlineCount: fleet.offlineCount,
              onlineCount: fleet.onlineCount,
              initialAvailability: 'unavailable',
            ),
          ),
        ),
        const SliverToBoxAdapter(child: ShiftHairlineDivider(indent: 40)),
      ],
      if (fleet.onlineCount > 0) ...<Widget>[
        SliverToBoxAdapter(
          child: ShiftRow(
            key: const ValueKey<String>('cameras_quick_online'),
            title: 'Online',
            value: formatCameraCount(fleet.onlineCount),
            leading: Icon(
              Icons.check_circle_outline_rounded,
              size: 18,
              color: palette.colors.muted,
            ),
            trailing: ShiftTrailing.chevron,
            onTap: () => _openGroupGrid(
              title: 'Online cameras',
              offlineCount: fleet.offlineCount,
              onlineCount: fleet.onlineCount,
              initialAvailability: 'available',
            ),
          ),
        ),
        const SliverToBoxAdapter(child: ShiftHairlineDivider(indent: 40)),
      ],
      if (pinned.isNotEmpty) ...<Widget>[
        SliverToBoxAdapter(
          child: ShiftSectionHeader(
            title: 'Pinned',
            trailing: Text(
              '${pinned.length}',
              style: ShiftTypography.narrow.rowFigure.toTextStyle(
                color: palette.colors.muted,
                platform: palette.platform,
              ),
            ),
          ),
        ),
        SliverToBoxAdapter(
          key: const ValueKey<String>('cameras_pinned_strip'),
          child: SizedBox(
            height: 158,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(
                horizontal: ShiftSpacing.side,
              ),
              itemCount: pinned.length,
              separatorBuilder: (_, _) =>
                  const SizedBox(width: ShiftSpacing.small),
              itemBuilder: (context, index) {
                final camera = pinned[index];
                return _CameraStripTile(
                  key: ValueKey<String>('pinned_camera_tile_${camera.id}'),
                  camera: camera,
                  snapshotQueue: widget.snapshotQueue,
                  isStarred: true,
                  onToggleStar: _canStar ? () => _toggleStar(camera) : null,
                  onTap: () => widget.onOpenCamera?.call(camera),
                );
              },
            ),
          ),
        ),
      ],
      if (motion.isNotEmpty) ...<Widget>[
        SliverToBoxAdapter(
          child: ShiftSectionHeader(
            title: 'Recent motion',
            trailing: Text(
              '${motion.length}',
              style: ShiftTypography.narrow.rowFigure.toTextStyle(
                color: palette.colors.muted,
                platform: palette.platform,
              ),
            ),
          ),
        ),
        SliverToBoxAdapter(
          key: const ValueKey<String>('cameras_recent_motion_strip'),
          child: SizedBox(
            height: 158,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(
                horizontal: ShiftSpacing.side,
              ),
              itemCount: motion.length,
              separatorBuilder: (_, _) =>
                  const SizedBox(width: ShiftSpacing.small),
              itemBuilder: (context, index) {
                final camera = motion[index];
                return _CameraStripTile(
                  key: ValueKey<String>('motion_camera_tile_${camera.id}'),
                  camera: camera,
                  snapshotQueue: widget.snapshotQueue,
                  subtitleOverride: _relativeMotionLabel(
                    camera.lastEventAt,
                    _now,
                  ),
                  isStarred: _starredIds.contains(camera.id),
                  onToggleStar: _canStar ? () => _toggleStar(camera) : null,
                  onTap: () => widget.onOpenCamera?.call(camera),
                );
              },
            ),
          ),
        ),
      ],
      SliverToBoxAdapter(
        key: const ValueKey<String>('cameras_group_section'),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            const ShiftSectionHeader(title: 'Groups'),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                0,
                ShiftSpacing.side,
                ShiftSpacing.small,
              ),
              child: Stack(
                fit: StackFit.passthrough,
                children: <Widget>[
                  ShiftPillSegmentedControl<CameraGroupBy>(
                    options: <ShiftSegmentOption<CameraGroupBy>>[
                      for (final by in CameraGroupBy.values)
                        ShiftSegmentOption<CameraGroupBy>(
                          value: by,
                          label: by.label,
                        ),
                    ],
                    selected: _groupBy,
                    onChanged: (next) => setState(() => _groupBy = next),
                  ),
                  Positioned.fill(
                    child: IgnorePointer(
                      child: ExcludeSemantics(
                        child: Padding(
                          padding: const EdgeInsets.all(4),
                          child: Row(
                            children: <Widget>[
                              for (final by in CameraGroupBy.values)
                                Expanded(
                                  child: SizedBox.expand(
                                    key: ValueKey<String>(
                                      'cameras_group_by_${by.name}',
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
      if (groups.isEmpty)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: ShiftSpacing.side,
              vertical: ShiftSpacing.medium,
            ),
            child: Text(
              'No ${_groupBy.label.toLowerCase()} tags reported.',
              style: ShiftTypography.detail.toTextStyle(
                color: palette.colors.muted,
                platform: palette.platform,
              ),
            ),
          ),
        )
      else
        SliverList.separated(
          itemCount: groups.length,
          separatorBuilder: (_, _) => const ShiftHairlineDivider(
            indent: ShiftSpacing.side,
            endIndent: ShiftSpacing.side,
          ),
          itemBuilder: (context, index) {
            final group = groups[index];
            final rowLabel = group.offlineCount > 0
                ? '${group.label} · ${formatCameraCount(group.offlineCount)} offline'
                : group.label;
            return ShiftGroupRow(
              key: ValueKey<String>(
                'camera_group_row_${group.groupBy.name}_${group.id}',
              ),
              label: rowLabel,
              count: group.totalCount,
              fraction: group.fraction,
              barColor: group.offlineCount > 0
                  ? palette.status.critical.fill
                  : palette.colors.muted.withValues(alpha: 0.45),
              trailing: ShiftTrailing.chevron,
              onTap: () => _openGroupGrid(
                title: group.label,
                groupBy: group.groupBy,
                rawKey: group.rawKey,
                onlineCount: group.onlineCount,
                offlineCount: group.offlineCount,
                initialAvailability: group.offlineCount > 0
                    ? 'unavailable'
                    : 'available',
              ),
            );
          },
        ),
    ];
  }

  List<Widget> _buildGridContentSlivers(ShiftPalette palette) {
    if ((_loading || _loadingFleet) && _cameras.isEmpty) {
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

    final activeError = _error ?? _fleetError;
    if (activeError != null && _cameras.isEmpty) {
      return <Widget>[
        SliverFillRemaining(
          hasScrollBody: false,
          child: ShiftErrorView(
            title: 'Could not load cameras',
            message: activeError,
            onRetry: _search.isNotEmpty || _hasActiveFilters
                ? _fetchFirstPage
                : _loadFleet,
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
                    if (_fleet != null && !_fleet!.isSmallFleet) {
                      return;
                    }
                    unawaited(_fetchFirstPage());
                  }
                : null,
          ),
        ),
      ];
    }

    final pinned = (_search.isEmpty && !_hasActiveFilters)
        ? _pinnedCameras
        : const <CameraSource>[];
    final hero = _cameras.first;
    final rest = _cameras.sublist(1);

    final slivers = <Widget>[
      if (pinned.isNotEmpty) ...<Widget>[
        SliverToBoxAdapter(
          child: ShiftSectionHeader(
            title: 'Pinned',
            padding: const EdgeInsets.fromLTRB(
              ShiftSpacing.side,
              0,
              ShiftSpacing.side,
              ShiftSpacing.small,
            ),
            trailing: Text(
              '${pinned.length}',
              style: ShiftTypography.narrow.rowFigure.toTextStyle(
                color: palette.colors.muted,
                platform: palette.platform,
              ),
            ),
          ),
        ),
        SliverToBoxAdapter(
          key: const ValueKey<String>('cameras_pinned_strip'),
          child: Padding(
            padding: const EdgeInsets.only(bottom: ShiftSpacing.medium),
            child: SizedBox(
              height: 158,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(
                  horizontal: ShiftSpacing.side,
                ),
                itemCount: pinned.length,
                separatorBuilder: (_, _) =>
                    const SizedBox(width: ShiftSpacing.small),
                itemBuilder: (context, index) {
                  final camera = pinned[index];
                  return _CameraStripTile(
                    key: ValueKey<String>('pinned_camera_tile_${camera.id}'),
                    camera: camera,
                    snapshotQueue: widget.snapshotQueue,
                    isStarred: true,
                    onToggleStar: _canStar ? () => _toggleStar(camera) : null,
                    onTap: () => widget.onOpenCamera?.call(camera),
                  );
                },
              ),
            ),
          ),
        ),
      ],
      SliverToBoxAdapter(
        child: _CameraTile(
          key: ValueKey<String>('camera_tile_${hero.id}'),
          camera: hero,
          snapshotQueue: widget.snapshotQueue,
          isHero: true,
          isStarred: _starredIds.contains(hero.id),
          onToggleStar: _canStar ? () => _toggleStar(hero) : null,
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
                  isStarred: _starredIds.contains(camera.id),
                  onToggleStar: _canStar ? () => _toggleStar(camera) : null,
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
                  isStarred: _starredIds.contains(camera.id),
                  onToggleStar: _canStar ? () => _toggleStar(camera) : null,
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

String _relativeMotionLabel(DateTime? eventAt, DateTime now) {
  if (eventAt == null) return 'Motion';
  final diff = now.toUtc().difference(eventAt.toUtc());
  if (diff.isNegative || diff.inMinutes < 1) return 'Just now';
  if (diff.inMinutes < 60) return '${diff.inMinutes}m ago';
  if (diff.inHours < 24) return '${diff.inHours}h ago';
  if (diff.inDays < 7) return '${diff.inDays}d ago';
  return DateFormat('MMM d').format(eventAt.toLocal());
}

class _CameraGroupGridScreen extends StatefulWidget {
  const _CameraGroupGridScreen({
    required this.title,
    required this.api,
    required this.snapshotQueue,
    this.groupBy,
    this.rawKey,
    this.onlineCount,
    this.offlineCount,
    this.initialAvailability = 'available',
    this.starredIds = const <String>{},
    this.onToggleStar,
    this.onOpenCamera,
    this.pageSize = 50,
  });

  final String title;
  final CameraApi api;
  final CameraSnapshotQueue snapshotQueue;
  final CameraGroupBy? groupBy;
  final String? rawKey;
  final int? onlineCount;
  final int? offlineCount;
  final String initialAvailability;
  final Set<String> starredIds;
  final Future<void> Function(CameraSource camera)? onToggleStar;
  final ValueChanged<CameraSource>? onOpenCamera;
  final int pageSize;

  @override
  State<_CameraGroupGridScreen> createState() => _CameraGroupGridScreenState();
}

class _CameraGroupGridScreenState extends State<_CameraGroupGridScreen> {
  final TextEditingController _searchController = TextEditingController();
  Timer? _debounce;

  late String _availability;
  late Set<String> _starredIds;
  String _search = '';
  List<CameraSource> _cameras = const [];
  String? _nextCursor;
  bool _loading = false;
  bool _loadingMore = false;
  String? _error;
  int _gen = 0;

  @override
  void initState() {
    super.initState();
    _availability = widget.initialAvailability;
    _starredIds = Set<String>.of(widget.starredIds);
    unawaited(_fetch());
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _fetch({bool isRefresh = false}) async {
    final gen = ++_gen;
    setState(() {
      _loading = true;
      _loadingMore = false;
      _error = null;
      _nextCursor = null;
      if (!isRefresh) _cameras = const <CameraSource>[];
    });
    try {
      final page = await widget.api.listCamerasByGroup(
        widget.groupBy,
        widget.rawKey,
        availability: _availability,
        search: _search.isEmpty ? null : _search,
        limit: widget.pageSize,
      );
      if (!mounted || gen != _gen) return;
      setState(() {
        _cameras = page.cameras;
        _nextCursor = page.nextCursor;
        _loading = false;
      });
    } on CameraApiException catch (error) {
      if (!mounted || gen != _gen) return;
      setState(() {
        _loading = false;
        _error = error.userMessage;
      });
    } on Object {
      if (!mounted || gen != _gen) return;
      setState(() {
        _loading = false;
        _error = 'Could not load cameras right now.';
      });
    }
  }

  Future<void> _loadMore() async {
    final cursor = _nextCursor;
    if (cursor == null || cursor.isEmpty || _loadingMore || _loading) return;
    final gen = _gen;
    setState(() => _loadingMore = true);
    try {
      final page = await widget.api.listCamerasByGroup(
        widget.groupBy,
        widget.rawKey,
        availability: _availability,
        search: _search.isEmpty ? null : _search,
        cursor: cursor,
        limit: widget.pageSize,
      );
      if (!mounted || gen != _gen) return;
      final seen = {for (final c in _cameras) c.id};
      setState(() {
        _cameras = <CameraSource>[
          ..._cameras,
          for (final c in page.cameras)
            if (seen.add(c.id)) c,
        ];
        _nextCursor = page.nextCursor;
        _loadingMore = false;
      });
    } on Object {
      if (!mounted || gen != _gen) return;
      setState(() => _loadingMore = false);
    }
  }

  void _onSearchChanged(String raw) {
    _debounce?.cancel();
    final trimmed = raw.trim();
    if (trimmed == _search) return;
    _debounce = Timer(const Duration(milliseconds: 250), () {
      if (!mounted) return;
      _search = trimmed;
      unawaited(_fetch());
    });
  }

  Future<void> _handleToggleStar(CameraSource camera) async {
    final toggle = widget.onToggleStar;
    if (toggle == null) return;
    setState(() {
      if (!_starredIds.remove(camera.id)) {
        _starredIds.add(camera.id);
      }
    });
    await toggle(camera);
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final bottomPad = MediaQuery.paddingOf(context).bottom + 24;
    final countParts = <String>[
      if (widget.offlineCount != null && widget.offlineCount! > 0)
        '${formatCameraCount(widget.offlineCount!)} offline',
      if (widget.onlineCount != null && widget.onlineCount! > 0)
        '${formatCameraCount(widget.onlineCount!)} online',
    ];

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: SafeArea(
        bottom: false,
        child: RefreshIndicator(
          onRefresh: () => _fetch(isRefresh: true),
          child: CustomScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            slivers: <Widget>[
              SliverToBoxAdapter(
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
                      const SizedBox(width: ShiftSpacing.small),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              widget.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: ShiftTypography.title.toTextStyle(
                                color: palette.colors.ink,
                                platform: palette.platform,
                              ),
                            ),
                            if (countParts.isNotEmpty)
                              Text(
                                countParts.join(' · '),
                                style: ShiftTypography.caption.toTextStyle(
                                  color: palette.colors.muted,
                                  platform: palette.platform,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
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
                  child: ShiftPillSegmentedControl<String>(
                    options: const <ShiftSegmentOption<String>>[
                      ShiftSegmentOption<String>(
                        value: 'unavailable',
                        label: 'Offline',
                      ),
                      ShiftSegmentOption<String>(
                        value: 'available',
                        label: 'Online',
                      ),
                    ],
                    selected: _availability,
                    onChanged: (next) {
                      if (next == _availability) return;
                      setState(() => _availability = next);
                      unawaited(_fetch());
                    },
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
                    key: const ValueKey<String>('group_cameras_search_field'),
                    controller: _searchController,
                    hintText: 'Search in ${widget.title}',
                    onChanged: _onSearchChanged,
                    onSubmitted: (raw) {
                      _debounce?.cancel();
                      _search = raw.trim();
                      unawaited(_fetch());
                    },
                    onClear: () {
                      _debounce?.cancel();
                      _searchController.clear();
                      _search = '';
                      unawaited(_fetch());
                    },
                  ),
                ),
              ),
              if (_loading && _cameras.isEmpty)
                SliverPadding(
                  padding: const EdgeInsets.symmetric(horizontal: 2),
                  sliver: SliverGrid.builder(
                    gridDelegate:
                        const SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: 2,
                          crossAxisSpacing: 2,
                          mainAxisSpacing: 16,
                          childAspectRatio: 16 / 13.5,
                        ),
                    itemCount: 6,
                    itemBuilder: (_, _) =>
                        ShiftSkeleton.block(height: 120, borderRadius: 0),
                  ),
                )
              else if (_error != null && _cameras.isEmpty)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: ShiftErrorView(
                    title: 'Could not load cameras',
                    message: _error!,
                    onRetry: _fetch,
                  ),
                )
              else if (_cameras.isEmpty)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: ShiftEmptyView(
                    icon: Icons.videocam_outlined,
                    title: _search.isNotEmpty
                        ? 'No matching cameras'
                        : 'No ${_availability == 'unavailable' ? 'offline' : 'online'} cameras',
                    message: _search.isNotEmpty
                        ? 'Try a different search term.'
                        : 'Nothing to show in this group right now.',
                  ),
                )
              else ...<Widget>[
                SliverGrid.builder(
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 2,
                    crossAxisSpacing: 2,
                    mainAxisSpacing: 16,
                    childAspectRatio: 16 / 13.5,
                  ),
                  itemCount: _cameras.length,
                  itemBuilder: (context, index) {
                    final camera = _cameras[index];
                    return _CameraTile(
                      key: ValueKey<String>('group_camera_tile_${camera.id}'),
                      camera: camera,
                      snapshotQueue: widget.snapshotQueue,
                      isHero: false,
                      isStarred: _starredIds.contains(camera.id),
                      onToggleStar: widget.onToggleStar != null
                          ? () => _handleToggleStar(camera)
                          : null,
                      onTap: () => widget.onOpenCamera?.call(camera),
                    );
                  },
                ),
                if (_nextCursor != null && _nextCursor!.isNotEmpty)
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
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Text('Load more'),
                        ),
                      ),
                    ),
                  ),
              ],
              SliverToBoxAdapter(child: SizedBox(height: bottomPad)),
            ],
          ),
        ),
      ),
    );
  }
}

class _CameraStripTile extends StatelessWidget {
  const _CameraStripTile({
    super.key,
    required this.camera,
    required this.snapshotQueue,
    required this.onTap,
    this.subtitleOverride,
    this.isStarred = false,
    this.onToggleStar,
  });

  final CameraSource camera;
  final CameraSnapshotQueue snapshotQueue;
  final VoidCallback onTap;
  final String? subtitleOverride;
  final bool isStarred;
  final VoidCallback? onToggleStar;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 196,
      child: _CameraTile(
        camera: camera,
        snapshotQueue: snapshotQueue,
        isHero: false,
        isCompactStrip: true,
        subtitleOverride: subtitleOverride,
        isStarred: isStarred,
        onToggleStar: onToggleStar,
        onTap: onTap,
      ),
    );
  }
}

class _CameraTile extends StatefulWidget {
  const _CameraTile({
    super.key,
    required this.camera,
    required this.snapshotQueue,
    required this.isHero,
    required this.onTap,
    this.isCompactStrip = false,
    this.subtitleOverride,
    this.isStarred = false,
    this.onToggleStar,
  });

  final CameraSource camera;
  final CameraSnapshotQueue snapshotQueue;
  final bool isHero;
  final bool isCompactStrip;
  final String? subtitleOverride;
  final bool isStarred;
  final VoidCallback? onToggleStar;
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
    final subtitleText =
        widget.subtitleOverride ??
        [
          stateLabel,
          if (siteOrVendor.isNotEmpty) siteOrVendor,
          if (!camera.isOnline && captureLabel.isNotEmpty) captureLabel,
        ].join(' ');
    final semantics = [
      camera.effectiveName,
      stateLabel,
      if (siteOrVendor.isNotEmpty) siteOrVendor,
      if (captureLabel.isNotEmpty) 'captured at $captureLabel',
      if (hasMotion) 'motion detected',
    ].join(', ');

    final horizontalPad = widget.isCompactStrip
        ? 4.0
        : (widget.isHero ? ShiftSpacing.side : 12.0);
    final imageChild = AspectRatio(
      aspectRatio: 16 / 9,
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          _buildImageArea(palette, captureLabel),
          if (widget.onToggleStar != null)
            Positioned(
              top: 6,
              right: 6,
              child: _StarOverlayButton(
                key: ValueKey<String>('camera_star_${camera.id}'),
                isStarred: widget.isStarred,
                onTap: widget.onToggleStar!,
              ),
            ),
        ],
      ),
    );

    return Semantics(
      button: true,
      label: semantics,
      child: InkWell(
        onTap: widget.onTap,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            widget.isCompactStrip
                ? ClipRRect(
                    borderRadius: BorderRadius.circular(ShiftRadii.small),
                    child: imageChild,
                  )
                : imageChild,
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
                                subtitleText,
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

class _StarOverlayButton extends StatelessWidget {
  const _StarOverlayButton({
    super.key,
    required this.isStarred,
    required this.onTap,
  });

  final bool isStarred;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: isStarred ? 'Unpin camera' : 'Pin camera',
      child: Material(
        color: Colors.black.withValues(alpha: 0.48),
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: SizedBox(
            width: 30,
            height: 30,
            child: Icon(
              isStarred ? Icons.star_rounded : Icons.star_border_rounded,
              size: 18,
              color: isStarred ? const Color(0xFFFFD54F) : Colors.white,
            ),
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

class _CamerasModeSwitcher extends StatelessWidget {
  const _CamerasModeSwitcher({required this.mode, required this.onChanged});

  final _CamerasViewMode mode;
  final ValueChanged<_CamerasViewMode> onChanged;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: palette.colors.subtle,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: _ModeTabButton(
              key: const ValueKey<String>('cameras_mode_cameras'),
              label: 'Live',
              icon: Icons.videocam_outlined,
              selected: mode == _CamerasViewMode.cameras,
              onTap: () => onChanged(_CamerasViewMode.cameras),
            ),
          ),
          Expanded(
            child: _ModeTabButton(
              key: const ValueKey<String>('cameras_mode_video_search'),
              label: 'Video search',
              icon: Icons.auto_awesome_rounded,
              selected: mode == _CamerasViewMode.videoSearch,
              onTap: () => onChanged(_CamerasViewMode.videoSearch),
            ),
          ),
        ],
      ),
    );
  }
}

class _ModeTabButton extends StatelessWidget {
  const _ModeTabButton({
    super.key,
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Material(
      color: selected ? palette.colors.surface : Colors.transparent,
      shape: const StadiumBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          height: 36,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: <Widget>[
                Icon(
                  icon,
                  size: 15,
                  color: selected ? palette.colors.ink : palette.colors.muted,
                ),
                const SizedBox(width: 5),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ShiftTypography.label
                        .toTextStyle(
                          color: selected
                              ? palette.colors.ink
                              : palette.colors.muted,
                          platform: palette.platform,
                        )
                        .copyWith(
                          fontSize: 13,
                          fontWeight: selected
                              ? FontWeight.w700
                              : FontWeight.w500,
                        ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _FleetSearchChip extends StatelessWidget {
  const _FleetSearchChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Material(
      color: selected ? palette.colors.ink : palette.colors.subtle,
      shape: const StadiumBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
          child: Text(
            label,
            style: ShiftTypography.caption
                .toTextStyle(
                  color: selected ? palette.colors.surface : palette.colors.ink,
                  platform: palette.platform,
                )
                .copyWith(fontWeight: FontWeight.w600),
          ),
        ),
      ),
    );
  }
}

class _FleetSemanticHitCard extends StatelessWidget {
  const _FleetSemanticHitCard({
    super.key,
    required this.hit,
    required this.snapshotQueue,
    required this.onTap,
  });

  final CameraSemanticSearchHit hit;
  final CameraSnapshotQueue snapshotQueue;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final subjectRaw = hit.objectClass ?? hit.regionKind;
    final subjectLabel = subjectRaw.trim().isEmpty
        ? 'Scene'
        : '${subjectRaw.trim()[0].toUpperCase()}${subjectRaw.trim().substring(1).replaceAll('_', ' ')}';
    final accent = cameraDetectionColor(subjectRaw);
    final timeLabel = DateFormat('MMM d, HH:mm:ss')
        .format(hit.bestAt.toLocal());

    return Material(
      color: palette.colors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(ShiftRadii.small),
        side: BorderSide(color: palette.colors.line),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              CameraBlockThumbnail(
                cameraId: hit.cameraSourceId,
                blockId: hit.catalogEntryId ?? '',
                snapshotQueue: snapshotQueue,
                width: 96,
                height: 60,
                fallbackIcon: cameraSubjectIcon(hit.objectClass),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Expanded(
                          child: Text(
                            hit.cameraDisplayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: ShiftTypography.label
                                .toTextStyle(
                                  color: palette.colors.ink,
                                  platform: palette.platform,
                                )
                                .copyWith(fontWeight: FontWeight.w700),
                          ),
                        ),
                        if (hit.cameraRetiredAt != null) ...<Widget>[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: palette.colors.subtle,
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Text(
                              'Removed',
                              style: ShiftTypography.caption
                                  .toTextStyle(
                                    color: palette.colors.muted,
                                    platform: palette.platform,
                                  )
                                  .copyWith(fontSize: 10.5),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 4),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: palette.colors.ink,
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            '${hit.scorePercent}%',
                            style: ShiftTypography.caption
                                .toTextStyle(
                                  color: palette.colors.surface,
                                  platform: palette.platform,
                                )
                                .copyWith(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w700,
                                ),
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: accent.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            subjectLabel,
                            style: ShiftTypography.caption
                                .toTextStyle(
                                  color: palette.colors.ink,
                                  platform: palette.platform,
                                )
                                .copyWith(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                ),
                          ),
                        ),
                        Text(
                          timeLabel,
                          style: ShiftTypography.caption.toTextStyle(
                            color: palette.colors.muted,
                            platform: palette.platform,
                          ),
                        ),
                      ],
                    ),
                    if (hit.captionText != null) ...<Widget>[
                      const SizedBox(height: 4),
                      Text(
                        hit.captionText!,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: ShiftTypography.caption.toTextStyle(
                          color: palette.colors.ink,
                          platform: palette.platform,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
