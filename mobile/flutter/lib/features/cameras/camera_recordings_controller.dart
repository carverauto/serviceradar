import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'camera_api.dart';
import 'camera_models.dart';

/// Maximum duration of a single mobile HLS playback ticket window.
const Duration maxPlaybackWindowDuration = Duration(minutes: 10);

/// Lead time before window end when the next playback window is prefetched.
const Duration playbackPrefetchLeadTime = Duration(seconds: 60);

/// Pre-roll offset applied when jumping directly to an event clip or search hit.
const int _eventClipPreRollUs = 2000000;

/// Temporal matching tolerance around playback offset for overlay detections.
const int _overlayToleranceUs = 1500000;

/// Returns `true` when [marker] represents a Smart object detection event.
bool isSmartCameraMarker(CameraEventMarker marker) =>
    marker.category.isSmart || marker.smartType == 'smart';

/// Immutable state for [CameraRecordingsController].
class CameraRecordingsState {
  const CameraRecordingsState({
    required this.selectedDay,
    this.isLoading = false,
    this.error,
    this.permissionDenied = false,
    this.coverage,
    this.activeWindow,
    this.playlistUri,
    this.currentBlockIndex,
    this.currentPosition = Duration.zero,
    this.isPlaying = false,
    this.gapNotice,
    this.nextRecordedAfterGap,
    this.clipsPage,
    this.isLoadingClips = false,
    this.clipsError,
    this.clipsSupported = true,
    this.clipsMode = CameraDetectionMode.smart,
    this.clipsModeUserSet = false,
    this.clipsCategory = CameraDetectionCategory.all,
    this.minConfidence = 50,
    this.mutedSources = const {},
    this.mutedLabels = const {},
    this.minSeverity = 0,
    this.selectedClipId,
    this.overlayDetections = const [],
    this.showOverlays = true,
    this.highlightFrameId,
    this.searchQuery = '',
    this.searchObjectClass,
    this.searchResults = const [],
    this.isSearching = false,
    this.searchExecuted = false,
    this.searchError,
    this.searchUnavailable = false,
  });

  final DateTime selectedDay;
  final bool isLoading;
  final String? error;
  final bool permissionDenied;
  final CameraTimelineCoverage? coverage;
  final CameraPlaybackWindow? activeWindow;
  final Uri? playlistUri;
  final int? currentBlockIndex;
  final Duration currentPosition;
  final bool isPlaying;
  final String? gapNotice;
  final DateTime? nextRecordedAfterGap;

  final CameraEventClipsPage? clipsPage;
  final bool isLoadingClips;
  final String? clipsError;
  final bool clipsSupported;
  final CameraDetectionMode clipsMode;
  final bool clipsModeUserSet;
  final CameraDetectionCategory clipsCategory;
  final int minConfidence;
  final Set<String> mutedSources;
  final Set<String> mutedLabels;
  final int minSeverity;
  final String? selectedClipId;

  /// Number of active source/label mute rules plus severity threshold.
  int get activeVisibilityFilterCount =>
      mutedSources.length + mutedLabels.length + (minSeverity > 0 ? 1 : 0);

  /// True when any source mute, label mute, or minimum severity filter is active.
  bool get hasActiveVisibilityFilters => activeVisibilityFilterCount > 0;

  final List<CameraOverlayDetection> overlayDetections;
  final bool showOverlays;
  final String? highlightFrameId;

  final String searchQuery;
  final String? searchObjectClass;
  final List<CameraSemanticSearchHit> searchResults;
  final bool isSearching;
  final bool searchExecuted;
  final String? searchError;
  final bool searchUnavailable;

  CameraRecordingsState copyWith({
    DateTime? selectedDay,
    bool? isLoading,
    String? error,
    bool clearError = false,
    bool? permissionDenied,
    CameraTimelineCoverage? coverage,
    bool clearCoverage = false,
    CameraPlaybackWindow? activeWindow,
    Uri? playlistUri,
    bool clearActiveWindow = false,
    int? currentBlockIndex,
    bool clearCurrentBlockIndex = false,
    Duration? currentPosition,
    bool? isPlaying,
    String? gapNotice,
    DateTime? nextRecordedAfterGap,
    bool clearGapNotice = false,
    CameraEventClipsPage? clipsPage,
    bool clearClipsPage = false,
    bool? isLoadingClips,
    String? clipsError,
    bool clearClipsError = false,
    bool? clipsSupported,
    CameraDetectionMode? clipsMode,
    bool? clipsModeUserSet,
    CameraDetectionCategory? clipsCategory,
    int? minConfidence,
    Set<String>? mutedSources,
    Set<String>? mutedLabels,
    int? minSeverity,
    String? selectedClipId,
    bool clearSelectedClipId = false,
    List<CameraOverlayDetection>? overlayDetections,
    bool? showOverlays,
    String? highlightFrameId,
    bool clearHighlightFrameId = false,
    String? searchQuery,
    String? searchObjectClass,
    bool clearSearchObjectClass = false,
    List<CameraSemanticSearchHit>? searchResults,
    bool? isSearching,
    bool? searchExecuted,
    String? searchError,
    bool clearSearchError = false,
    bool? searchUnavailable,
  }) {
    return CameraRecordingsState(
      selectedDay: selectedDay ?? this.selectedDay,
      isLoading: isLoading ?? this.isLoading,
      error: clearError ? null : (error ?? this.error),
      permissionDenied: permissionDenied ?? this.permissionDenied,
      coverage: clearCoverage ? null : (coverage ?? this.coverage),
      activeWindow: clearActiveWindow
          ? null
          : (activeWindow ?? this.activeWindow),
      playlistUri: clearActiveWindow ? null : (playlistUri ?? this.playlistUri),
      currentBlockIndex: clearCurrentBlockIndex
          ? null
          : (currentBlockIndex ?? this.currentBlockIndex),
      currentPosition: currentPosition ?? this.currentPosition,
      isPlaying: isPlaying ?? this.isPlaying,
      gapNotice: clearGapNotice ? null : (gapNotice ?? this.gapNotice),
      nextRecordedAfterGap: clearGapNotice
          ? null
          : (nextRecordedAfterGap ?? this.nextRecordedAfterGap),
      clipsPage: clearClipsPage ? null : (clipsPage ?? this.clipsPage),
      isLoadingClips: isLoadingClips ?? this.isLoadingClips,
      clipsError: clearClipsError ? null : (clipsError ?? this.clipsError),
      clipsSupported: clipsSupported ?? this.clipsSupported,
      clipsMode: clipsMode ?? this.clipsMode,
      clipsModeUserSet: clipsModeUserSet ?? this.clipsModeUserSet,
      clipsCategory: clipsCategory ?? this.clipsCategory,
      minConfidence: minConfidence ?? this.minConfidence,
      mutedSources: mutedSources ?? this.mutedSources,
      mutedLabels: mutedLabels ?? this.mutedLabels,
      minSeverity: minSeverity ?? this.minSeverity,
      selectedClipId: clearSelectedClipId
          ? null
          : (selectedClipId ?? this.selectedClipId),
      overlayDetections: overlayDetections ?? this.overlayDetections,
      showOverlays: showOverlays ?? this.showOverlays,
      highlightFrameId: clearHighlightFrameId
          ? null
          : (highlightFrameId ?? this.highlightFrameId),
      searchQuery: searchQuery ?? this.searchQuery,
      searchObjectClass: clearSearchObjectClass
          ? null
          : (searchObjectClass ?? this.searchObjectClass),
      searchResults: searchResults ?? this.searchResults,
      isSearching: isSearching ?? this.isSearching,
      searchExecuted: searchExecuted ?? this.searchExecuted,
      searchError: clearSearchError ? null : (searchError ?? this.searchError),
      searchUnavailable: searchUnavailable ?? this.searchUnavailable,
    );
  }
}

/// Manages local-day timeline coverage, bounded HLS playback windows, window
/// prefetching, silent ticket renewal, event clips, semantic search, detection
/// overlays, and gap/block navigation.
class CameraRecordingsController extends ChangeNotifier {
  CameraRecordingsController({
    required this.api,
    required this.cameraSourceId,
    required this.baseUri,
    DateTime? initialDay,
  }) : _state = CameraRecordingsState(
         selectedDay: _localMidnight(initialDay ?? DateTime.now()),
       );

  final CameraApi api;
  final String cameraSourceId;
  final Uri baseUri;

  CameraRecordingsState _state;
  CameraRecordingsState get state => _state;

  CameraPlaybackWindow? _prefetchedWindow;
  CameraPlaybackWindow? get prefetchedWindow => _prefetchedWindow;
  CameraPlaybackWindow? _prefetchedAfter;
  int? _prefetchingFromUs;
  Future<void>? _prefetchInFlight;
  int? _renewingGeneration;
  int _generation = 0;
  int _clipsGeneration = 0;
  int _playbackGeneration = 0;
  int _searchGeneration = 0;
  bool _disposed = false;
  String? _activeStreamProfileId;

  List<CameraTimelineBlock> get playableBlocks {
    final blocks = _state.coverage?.blocks ?? const <CameraTimelineBlock>[];
    final playable = blocks.where((b) => b.playable).toList()
      ..sort((a, b) => a.timelineStartUs.compareTo(b.timelineStartUs));
    return playable;
  }

  /// Markers overlapping the active playback window, excluding raw recording
  /// blocks. In [CameraDetectionMode.smart], keeps only Smart object detection
  /// markers. Otherwise orders Basic first and Smart last so Smart paints on top.
  List<CameraEventMarker> get activeWindowMarkers {
    final active = _state.activeWindow;
    final markers = _state.clipsPage?.markers ?? const <CameraEventMarker>[];
    if (active == null || markers.isEmpty) return const [];

    final onlySmart = _state.clipsMode == CameraDetectionMode.smart;
    final basic = <CameraEventMarker>[];
    final smart = <CameraEventMarker>[];
    for (final marker in markers) {
      if (marker.category == CameraDetectionCategory.recording) continue;
      final mStart = marker.startUs <= marker.endUs
          ? marker.startUs
          : marker.peakTsUs;
      final mEnd = marker.endUs >= marker.startUs
          ? marker.endUs
          : marker.peakTsUs;
      final overlaps = mEnd >= active.fromUs && mStart <= active.toUs;
      if (!overlaps) continue;
      if (isSmartCameraMarker(marker)) {
        smart.add(marker);
      } else if (!onlySmart) {
        basic.add(marker);
      }
    }
    return List.unmodifiable(<CameraEventMarker>[...basic, ...smart]);
  }

  /// Smart object detection clips (`person`, `vehicle`, `animal`, `package`,
  /// `customDetection`) from the currently loaded clips page.
  List<CameraEventClip> get smartClips {
    final clips = _state.clipsPage?.clips ?? const <CameraEventClip>[];
    if (clips.isEmpty) return const [];
    return clips.where((c) => c.category.isSmart).toList(growable: false);
  }

  /// Loads coverage and event clips for the local calendar day `[00:00, 24:00)`.
  ///
  /// Coverage and clips run in parallel with independent generation guards so
  /// a 404 or failure on clips never disrupts timeline coverage.
  Future<void> loadDay(DateTime localDay, {String? streamProfileId}) async {
    if (_disposed) return;
    final dayStart = _localMidnight(localDay);
    final dayEnd = DateTime(dayStart.year, dayStart.month, dayStart.day + 1);
    final fromUs = dayStart.toUtc().microsecondsSinceEpoch;
    final toUs = dayEnd.toUtc().microsecondsSinceEpoch;
    final gen = ++_generation;
    final clipsGen = ++_clipsGeneration;
    _playbackGeneration++;
    final sameDay =
        _state.selectedDay == dayStart &&
        _activeStreamProfileId == streamProfileId;
    _activeStreamProfileId = streamProfileId;
    _clearPrefetch();

    _setState(
      _state.copyWith(
        selectedDay: dayStart,
        clearCoverage: !sameDay,
        isLoading: true,
        clearError: true,
        permissionDenied: false,
        clearActiveWindow: true,
        clearCurrentBlockIndex: true,
        currentPosition: Duration.zero,
        isPlaying: false,
        clearGapNotice: true,
        clearClipsPage: !sameDay,
        isLoadingClips: true,
        clearClipsError: true,
        clipsMode: sameDay ? _state.clipsMode : CameraDetectionMode.smart,
        clipsModeUserSet: sameDay ? _state.clipsModeUserSet : false,
        clipsCategory: sameDay
            ? _state.clipsCategory
            : CameraDetectionCategory.all,
        clearSelectedClipId: true,
        overlayDetections: const [],
        clearHighlightFrameId: true,
      ),
    );

    await Future.wait<void>([
      _fetchCoverage(
        gen: gen,
        fromUs: fromUs,
        toUs: toUs,
        streamProfileId: streamProfileId,
      ),
      _fetchClipsWithSmartDefault(
        clipsGen: clipsGen,
        fromUs: fromUs,
        toUs: toUs,
        streamProfileId: streamProfileId,
      ),
    ]);
  }

  Future<void> _fetchCoverage({
    required int gen,
    required int fromUs,
    required int toUs,
    required String? streamProfileId,
  }) async {
    try {
      final coverage = await api.fetchTimeline(
        cameraSourceId,
        fromUs: fromUs,
        toUs: toUs,
        streamProfileId: streamProfileId,
      );
      if (!_isCurrent(gen)) return;
      _setState(
        _state.copyWith(
          isLoading: false,
          coverage: coverage,
          clearError: true,
          permissionDenied: false,
        ),
      );
    } on CameraApiException catch (error) {
      if (!_isCurrent(gen)) return;
      final denied = error.statusCode == 403 || error.code == 'forbidden';
      _setState(
        _state.copyWith(
          isLoading: false,
          permissionDenied: denied,
          error: denied
              ? 'You do not have permission to view recordings for this camera.'
              : error.userMessage,
          clearCoverage: denied,
        ),
      );
    } on Object {
      if (!_isCurrent(gen)) return;
      _setState(
        _state.copyWith(
          isLoading: false,
          error: 'Could not load recordings for this day.',
        ),
      );
    }
  }

  Future<void> _fetchClipsWithSmartDefault({
    required int clipsGen,
    required int fromUs,
    required int toUs,
    required String? streamProfileId,
    int page = 1,
  }) async {
    final requestedMode = _state.clipsModeUserSet
        ? _state.clipsMode
        : CameraDetectionMode.smart;
    final category = _state.clipsCategory;

    try {
      final result = await api.fetchTimelineClips(
        cameraSourceId,
        fromUs: fromUs,
        toUs: toUs,
        streamProfileId: streamProfileId,
        mode: requestedMode,
        category: category,
        minConfidence: _state.minConfidence,
        mutedSources: _state.mutedSources.toList(growable: false),
        mutedLabels: _state.mutedLabels.toList(growable: false),
        minSeverity: _state.minSeverity > 0 ? _state.minSeverity : null,
        page: page,
      );
      if (!_isClipsCurrent(clipsGen)) return;

      _setState(
        _state.copyWith(
          clipsPage: result,
          clipsMode: requestedMode,
          clipsSupported: true,
          isLoadingClips: false,
          clearClipsError: true,
        ),
      );
    } on CameraApiException catch (error) {
      if (!_isClipsCurrent(clipsGen)) return;
      if (error.statusCode == 404 || error.code == 'route_not_found') {
        _setState(
          _state.copyWith(
            clipsSupported: false,
            clearClipsPage: true,
            isLoadingClips: false,
            clearClipsError: true,
          ),
        );
        return;
      }
      _setState(
        _state.copyWith(isLoadingClips: false, clipsError: error.userMessage),
      );
    } on Object {
      if (!_isClipsCurrent(clipsGen)) return;
      _setState(
        _state.copyWith(
          isLoadingClips: false,
          clipsError: 'Could not load event clips for this day.',
        ),
      );
    }
  }

  Future<void> setClipsMode(CameraDetectionMode mode) {
    if (_disposed) return Future.value();
    final reconciledCategory = _reconcileCategoryForMode(
      mode,
      _state.clipsCategory,
    );
    _setState(
      _state.copyWith(
        clipsMode: mode,
        clipsModeUserSet: true,
        clipsCategory: reconciledCategory,
        isLoadingClips: true,
        clearClipsError: true,
      ),
    );
    return _reloadClips(page: 1);
  }

  Future<void> setClipsCategory(CameraDetectionCategory category) {
    if (_disposed) return Future.value();
    final reconciledMode = _reconcileModeForCategory(
      category,
      _state.clipsMode,
    );
    _setState(
      _state.copyWith(
        clipsMode: reconciledMode,
        clipsModeUserSet: true,
        clipsCategory: category,
        isLoadingClips: true,
        clearClipsError: true,
      ),
    );
    return _reloadClips(page: 1);
  }

  Future<void> setMinConfidence(int percent) {
    if (_disposed) return Future.value();
    final clamped = percent.clamp(30, 95);
    _setState(
      _state.copyWith(
        minConfidence: clamped,
        isLoadingClips: true,
        clearClipsError: true,
      ),
    );
    return _reloadClips(page: 1);
  }

  Future<void> toggleMutedSource(String sourceKind) {
    if (_disposed) return Future.value();
    final normalized = sourceKind.trim().toLowerCase();
    if (normalized.isEmpty) return Future.value();
    final next = Set<String>.of(_state.mutedSources);
    if (!next.remove(normalized)) {
      next.add(normalized);
    }
    _setState(
      _state.copyWith(
        mutedSources: Set<String>.unmodifiable(next),
        isLoadingClips: true,
        clearClipsError: true,
      ),
    );
    return _reloadClips(page: 1);
  }

  Future<void> toggleMutedLabel(String labelKey) {
    if (_disposed) return Future.value();
    final normalized = labelKey.trim();
    if (normalized.isEmpty) return Future.value();
    final next = Set<String>.of(_state.mutedLabels);
    if (!next.remove(normalized)) {
      next.add(normalized);
    }
    _setState(
      _state.copyWith(
        mutedLabels: Set<String>.unmodifiable(next),
        isLoadingClips: true,
        clearClipsError: true,
      ),
    );
    return _reloadClips(page: 1);
  }

  Future<void> setMinSeverity(int severity) {
    if (_disposed) return Future.value();
    final clamped = severity < 0 ? 0 : severity;
    _setState(
      _state.copyWith(
        minSeverity: clamped,
        isLoadingClips: true,
        clearClipsError: true,
      ),
    );
    return _reloadClips(page: 1);
  }

  Future<void> resetVisibilityFilters() {
    if (_disposed) return Future.value();
    _setState(
      _state.copyWith(
        mutedSources: const <String>{},
        mutedLabels: const <String>{},
        minSeverity: 0,
        isLoadingClips: true,
        clearClipsError: true,
      ),
    );
    return _reloadClips(page: 1);
  }

  Future<void> loadClipsPage(int page) {
    if (_disposed) return Future.value();
    final clamped = page < 1 ? 1 : page;
    _setState(_state.copyWith(isLoadingClips: true, clearClipsError: true));
    return _reloadClips(page: clamped);
  }

  Future<void> _reloadClips({required int page}) {
    final bounds = _currentDayBoundsUs();
    final clipsGen = ++_clipsGeneration;
    return _fetchClipsWithSmartDefault(
      clipsGen: clipsGen,
      fromUs: bounds.fromUs,
      toUs: bounds.toUs,
      streamProfileId: _activeStreamProfileId,
      page: page,
    );
  }

  void toggleOverlays() {
    if (_disposed) return;
    _setState(_state.copyWith(showOverlays: !_state.showOverlays));
  }

  void setShowOverlays(bool visible) {
    if (_disposed) return;
    _setState(_state.copyWith(showOverlays: visible));
  }

  /// Runs semantic video search scoped to this camera and the selected day (or
  /// the last 24 hours when coverage has not loaded yet).
  Future<void> runSemanticSearch(String query, {String? objectClass}) async {
    if (_disposed) return;
    final trimmed = query.trim();
    if (trimmed.isEmpty) {
      clearSemanticSearch();
      return;
    }

    final normalizedClass = _normalizeObjectClass(objectClass);
    final gen = ++_searchGeneration;

    int fromUs;
    int toUs;
    final coverage = _state.coverage;
    if (coverage != null && coverage.toUs > coverage.fromUs) {
      fromUs = coverage.fromUs;
      toUs = coverage.toUs;
    } else {
      final now = DateTime.now().toUtc();
      toUs = now.microsecondsSinceEpoch;
      fromUs = now.subtract(const Duration(hours: 24)).microsecondsSinceEpoch;
    }

    _setState(
      _state.copyWith(
        searchQuery: trimmed,
        searchObjectClass: normalizedClass,
        clearSearchObjectClass: normalizedClass == null,
        isSearching: true,
        searchExecuted: true,
        clearSearchError: true,
        searchUnavailable: false,
      ),
    );

    try {
      final result = await api.searchClips(
        query: trimmed,
        cameraSourceId: cameraSourceId,
        fromUs: fromUs,
        toUs: toUs,
        objectClass: normalizedClass,
      );
      if (!_isSearchCurrent(gen)) return;
      _setState(
        _state.copyWith(
          searchResults: result.results,
          isSearching: false,
          searchExecuted: true,
          clearSearchError: true,
          searchUnavailable: false,
        ),
      );
    } on CameraApiException catch (error) {
      if (!_isSearchCurrent(gen)) return;
      final unavailable =
          error.statusCode == 503 ||
          error.code == 'search_unavailable' ||
          error.code == 'search_embedder_unavailable' ||
          error.code == 'semantic_search_unavailable';
      _setState(
        _state.copyWith(
          searchResults: const [],
          isSearching: false,
          searchExecuted: true,
          searchUnavailable: unavailable,
          searchError: error.userMessage,
        ),
      );
    } on Object {
      if (!_isSearchCurrent(gen)) return;
      _setState(
        _state.copyWith(
          searchResults: const [],
          isSearching: false,
          searchExecuted: true,
          searchUnavailable: false,
          searchError: 'Search could not be completed. Please try again.',
        ),
      );
    }
  }

  void clearSemanticSearch() {
    if (_disposed) return;
    _searchGeneration++;
    _setState(
      _state.copyWith(
        searchQuery: '',
        clearSearchObjectClass: true,
        searchResults: const [],
        isSearching: false,
        searchExecuted: false,
        clearSearchError: true,
        searchUnavailable: false,
      ),
    );
  }

  /// Opens playback starting shortly before [clip] (2s pre-roll), highlights its
  /// visual frame, seeds its bounding box immediately, and loads window overlays.
  Future<CameraPlaybackWindow?> playClip(CameraEventClip clip) {
    if (_disposed) return Future.value(null);
    final dayStartUs = _currentDayBoundsUs().fromUs;
    final preRollUs = _computePreRollStartUs(
      startUs: clip.startUs,
      dayStartUs: dayStartUs,
    );
    final seedDetections = <CameraOverlayDetection>[
      if (clip.bbox != null)
        CameraOverlayDetection(
          visualFrameId: clip.visualFrameId,
          timelineTsUs: clip.peakTsUs,
          startUs: clip.startUs,
          endUs: clip.endUs,
          bbox: clip.bbox!,
          objectClass: clip.category.wireName,
          score: clip.confidence,
          dominantColors: clip.dominantColors,
        ),
    ];
    return _playFromInternal(
      DateTime.fromMicrosecondsSinceEpoch(preRollUs, isUtc: true),
      selectedClipId: clip.id,
      highlightFrameId: clip.visualFrameId,
      seedDetections: seedDetections,
      updateSelection: true,
    );
  }

  /// Switches to the hit's local day if needed, starts playback with a 2s
  /// pre-roll, seeds hit detections immediately, and loads window overlays.
  Future<CameraPlaybackWindow?> playSemanticHit(
    CameraSemanticSearchHit hit,
  ) async {
    if (_disposed) return null;
    final hitLocalDay = _localMidnight(hit.bestAt);
    if (hitLocalDay != _state.selectedDay) {
      await loadDay(hitLocalDay, streamProfileId: _activeStreamProfileId);
      if (_disposed) return null;
    }

    final dayStartUs = _currentDayBoundsUs().fromUs;
    final preRollUs = _computePreRollStartUs(
      startUs: hit.clipStartUs,
      dayStartUs: dayStartUs,
    );

    final seedDetections = hit.frameDetections.isNotEmpty
        ? hit.frameDetections
        : <CameraOverlayDetection>[
            if (hit.bbox != null)
              CameraOverlayDetection(
                visualFrameId: hit.visualFrameId,
                timelineTsUs: hit.bestTimelineTsUs,
                startUs: hit.clipStartUs,
                endUs: hit.clipEndUs,
                bbox: hit.bbox!,
                objectClass: hit.objectClass ?? hit.regionKind,
                score: hit.score,
                dominantColors: hit.dominantColors,
                timeBasis: hit.timeBasis,
              ),
          ];

    return _playFromInternal(
      DateTime.fromMicrosecondsSinceEpoch(preRollUs, isUtc: true),
      highlightFrameId: hit.visualFrameId,
      seedDetections: seedDetections,
      updateSelection: true,
    );
  }

  /// Returns overlay detections matching [playbackOffset] within ±1.5s or
  /// spanning `[startUs, endUs]`, filtered by `minConfidence / 100.0`.
  List<CameraOverlayDetection> activeOverlaysAt(Duration playbackOffset) {
    final active = _state.activeWindow;
    if (!_state.showOverlays ||
        active == null ||
        _state.overlayDetections.isEmpty) {
      return const [];
    }
    final offsetUs = playbackOffset < Duration.zero
        ? 0
        : playbackOffset.inMicroseconds;
    final currentUs = active.fromUs + offsetUs;
    final threshold = _state.minConfidence / 100.0;

    return _state.overlayDetections
        .where((det) {
          final score = det.score;
          if (score != null && score < threshold) return false;
          final startUs = det.startUs;
          final endUs = det.endUs;
          if (startUs != null &&
              endUs != null &&
              endUs > startUs &&
              currentUs >= startUs &&
              currentUs <= endUs) {
            return true;
          }
          return (det.timelineTsUs - currentUs).abs() <= _overlayToleranceUs;
        })
        .toList(growable: false);
  }

  /// Opens a playback window starting at [targetUtc] capped at 10 minutes.
  ///
  /// If [targetUtc] falls inside a gap, records [CameraRecordingsState.gapNotice]
  /// and [CameraRecordingsState.nextRecordedAfterGap].
  Future<CameraPlaybackWindow?> playFrom(
    DateTime targetUtc, {
    String? streamProfileId,
  }) {
    return _playFromInternal(targetUtc, streamProfileId: streamProfileId);
  }

  List<CameraOverlayDetection> _playbackSeedDetections = const [];

  Future<CameraPlaybackWindow?> _playFromInternal(
    DateTime targetUtc, {
    String? streamProfileId,
    String? selectedClipId,
    String? highlightFrameId,
    List<CameraOverlayDetection> seedDetections = const [],
    bool updateSelection = false,
  }) async {
    if (_disposed) return null;
    final profileId = streamProfileId ?? _activeStreamProfileId;
    _activeStreamProfileId = profileId;
    final utc = targetUtc.toUtc();
    final targetUs = utc.microsecondsSinceEpoch;
    final blocks = playableBlocks;
    final gen = ++_playbackGeneration;
    _playbackSeedDetections = seedDetections;
    _clearPrefetch();
    if (_state.activeWindow != null || updateSelection) {
      _setState(
        _state.copyWith(
          clearActiveWindow: _state.activeWindow != null,
          clearCurrentBlockIndex: _state.activeWindow != null,
          currentPosition: _state.activeWindow != null
              ? Duration.zero
              : _state.currentPosition,
          isPlaying: _state.activeWindow != null ? false : _state.isPlaying,
          selectedClipId: updateSelection ? selectedClipId : null,
          clearSelectedClipId: updateSelection && selectedClipId == null,
          highlightFrameId: updateSelection ? highlightFrameId : null,
          clearHighlightFrameId: updateSelection && highlightFrameId == null,
          overlayDetections: List.unmodifiable(seedDetections),
        ),
      );
    }

    final gap = _findGapAt(targetUs);
    final insidePlayable = _findPlayableBlockIndexAt(blocks, targetUs);
    if (gap != null || (blocks.isNotEmpty && insidePlayable == null)) {
      final nextBlock = _findFirstBlockAfter(blocks, targetUs);
      _setState(
        _state.copyWith(
          clearActiveWindow: true,
          clearCurrentBlockIndex: true,
          currentPosition: Duration.zero,
          isPlaying: false,
          gapNotice: gap?.humanReason ?? 'No recording at this time',
          nextRecordedAfterGap: nextBlock?.startAt,
          overlayDetections: const [],
        ),
      );
      return null;
    }

    final windowBounds = _computeWindowBounds(targetUs);

    try {
      final window = await api.createPlaybackWindow(
        cameraSourceId,
        fromUs: windowBounds.fromUs,
        toUs: windowBounds.toUs,
        streamProfileId: profileId,
      );
      if (!_isPlaybackCurrent(gen)) return null;
      _setState(
        _state.copyWith(
          activeWindow: window,
          playlistUri: window.resolvePlaylistUri(baseUri),
          currentBlockIndex: insidePlayable,
          currentPosition: Duration.zero,
          isPlaying: true,
          clearError: true,
          clearGapNotice: true,
          overlayDetections: List.unmodifiable(seedDetections),
        ),
      );
      unawaited(
        _loadOverlaysForActiveWindow(
          window,
          gen: gen,
          seedDetections: seedDetections,
        ),
      );
      return window;
    } on CameraApiException catch (error) {
      if (!_isPlaybackCurrent(gen)) return null;
      final denied = error.statusCode == 403 || error.code == 'forbidden';
      _clearPrefetch();
      _setState(
        _state.copyWith(
          permissionDenied: denied,
          clearActiveWindow: true,
          clearCurrentBlockIndex: true,
          currentPosition: Duration.zero,
          isPlaying: false,
          error: error.userMessage,
          overlayDetections: const [],
        ),
      );
      return null;
    } on Object {
      if (!_isPlaybackCurrent(gen)) return null;
      _clearPrefetch();
      _setState(
        _state.copyWith(
          clearActiveWindow: true,
          clearCurrentBlockIndex: true,
          currentPosition: Duration.zero,
          isPlaying: false,
          error: 'Could not start playback for this window.',
          overlayDetections: const [],
        ),
      );
      return null;
    }
  }

  Future<void> _loadOverlaysForActiveWindow(
    CameraPlaybackWindow window, {
    required int gen,
    List<CameraOverlayDetection> seedDetections = const [],
  }) async {
    try {
      final result = await api.fetchTimelineOverlays(
        cameraSourceId,
        fromUs: window.fromUs,
        toUs: window.toUs,
        streamProfileId: _activeStreamProfileId,
        highlightFrameId: _state.highlightFrameId,
        minConfidence: _state.minConfidence,
      );
      if (!_isPlaybackCurrent(gen) || !identical(_state.activeWindow, window)) {
        return;
      }
      if (result.detections.isNotEmpty) {
        _setState(_state.copyWith(overlayDetections: result.detections));
      } else if (seedDetections.isNotEmpty ||
          _state.overlayDetections.isNotEmpty) {
        _setState(
          _state.copyWith(overlayDetections: List.unmodifiable(seedDetections)),
        );
      }
    } on Object {
      // Overlay failures never block or interrupt playback.
    }
  }

  /// Syncs playback position and active block index from the active window,
  /// and prefetches the next <=10 minute playback window when playback is
  /// within [playbackPrefetchLeadTime] (60s) of the active window's end.
  Future<void> prefetchNextWindowIfNeeded(Duration currentOffset) async {
    if (_disposed) return;
    final active = _state.activeWindow;
    if (active == null) return;

    _syncPlaybackPosition(currentOffset);

    final effectiveOffset = currentOffset < Duration.zero
        ? Duration.zero
        : currentOffset;
    final remaining = active.duration - effectiveOffset;
    if (remaining > playbackPrefetchLeadTime) return;

    final nextFromUs = active.toUs;
    final coverageEndUs = _state.coverage?.toUs;
    if (coverageEndUs != null && nextFromUs >= coverageEndUs) return;
    if (identical(_prefetchedAfter, active) &&
        _prefetchedWindow?.fromUs == nextFromUs) {
      return;
    }
    if (_prefetchingFromUs == nextFromUs) {
      await _prefetchInFlight;
      return;
    }

    final bounds = _computeWindowBounds(nextFromUs);
    if (bounds.toUs <= bounds.fromUs) return;

    final gen = _playbackGeneration;
    _prefetchingFromUs = nextFromUs;
    final done = Completer<void>();
    _prefetchInFlight = done.future;
    try {
      final window = await api.createPlaybackWindow(
        cameraSourceId,
        fromUs: bounds.fromUs,
        toUs: bounds.toUs,
        streamProfileId: _activeStreamProfileId,
      );
      if (!_isPlaybackCurrent(gen) || !identical(_state.activeWindow, active)) {
        return;
      }
      _prefetchedWindow = window;
      _prefetchedAfter = active;
    } on Object {
      // Prefetch failures are silent so current playback keeps running.
    } finally {
      if (_isPlaybackCurrent(gen) &&
          identical(_state.activeWindow, active) &&
          _prefetchingFromUs == nextFromUs) {
        _prefetchingFromUs = null;
      }
      done.complete();
    }
  }

  /// Promotes a prefetched window to active playback.
  bool activatePrefetchedWindow() {
    final next = _prefetchedWindow;
    final origin = _prefetchedAfter;
    final active = _state.activeWindow;
    _prefetchedWindow = null;
    _prefetchedAfter = null;
    if (next == null ||
        origin == null ||
        _disposed ||
        active == null ||
        !identical(origin, active)) {
      return false;
    }
    final nextBlockIndex = _findPlayableBlockIndexAt(
      playableBlocks,
      next.fromUs,
    );
    final gen = _playbackGeneration;
    _setState(
      _state.copyWith(
        activeWindow: next,
        playlistUri: next.resolvePlaylistUri(baseUri),
        currentBlockIndex: nextBlockIndex,
        clearCurrentBlockIndex: nextBlockIndex == null,
        currentPosition: Duration.zero,
        isPlaying: true,
        clearGapNotice: true,
        overlayDetections: const [],
      ),
    );
    unawaited(_loadOverlaysForActiveWindow(next, gen: gen));
    return true;
  }

  /// Silently renews an expired playback ticket at [resumeAtUtc] without
  /// surfacing an error to the user.
  Future<CameraPlaybackWindow?> renewExpiredTicket(DateTime resumeAtUtc) async {
    final gen = _playbackGeneration;
    if (_disposed || _renewingGeneration == gen) return null;
    _renewingGeneration = gen;
    final bounds = _computeWindowBounds(
      resumeAtUtc.toUtc().microsecondsSinceEpoch,
    );
    try {
      final window = await api.createPlaybackWindow(
        cameraSourceId,
        fromUs: bounds.fromUs,
        toUs: bounds.toUs,
        streamProfileId: _activeStreamProfileId,
      );
      if (!_isPlaybackCurrent(gen)) return null;
      _clearPrefetch();
      final nextBlockIndex = _findPlayableBlockIndexAt(
        playableBlocks,
        window.fromUs,
      );
      _setState(
        _state.copyWith(
          activeWindow: window,
          playlistUri: window.resolvePlaylistUri(baseUri),
          currentBlockIndex: nextBlockIndex,
          clearCurrentBlockIndex: nextBlockIndex == null,
          currentPosition: Duration.zero,
          clearError: true,
          overlayDetections: List.unmodifiable(_playbackSeedDetections),
        ),
      );
      unawaited(
        _loadOverlaysForActiveWindow(
          window,
          gen: gen,
          seedDetections: _playbackSeedDetections,
        ),
      );
      return window;
    } on Object {
      // Silent renewal never replaces active playback state with an error.
      return null;
    } finally {
      if (_renewingGeneration == gen) _renewingGeneration = null;
    }
  }

  /// Stops recorded playback and invalidates pending playback requests.
  void stopPlayback() {
    if (_disposed) return;
    _playbackGeneration++;
    _clearPrefetch();
    _setState(
      _state.copyWith(
        clearActiveWindow: true,
        clearCurrentBlockIndex: true,
        currentPosition: Duration.zero,
        isPlaying: false,
        clearGapNotice: true,
        clearSelectedClipId: true,
        clearHighlightFrameId: true,
        overlayDetections: const [],
      ),
    );
  }

  /// Steps to the previous playable block and starts playback from its start.
  Future<CameraPlaybackWindow?> stepPreviousBlock() {
    final blocks = playableBlocks;
    if (blocks.isEmpty) return Future.value(null);
    final current = _state.currentBlockIndex;
    final int prevIndex;
    if (current != null) {
      prevIndex = (current - 1).clamp(0, blocks.length - 1);
    } else if (_state.activeWindow != null) {
      final absUs =
          _state.activeWindow!.fromUs + _state.currentPosition.inMicroseconds;
      prevIndex = _findLastBlockIndexBefore(blocks, absUs) ?? 0;
    } else {
      prevIndex = blocks.length - 1;
    }
    return playFrom(blocks[prevIndex].startAt);
  }

  /// Steps to the next playable block and starts playback from its start.
  Future<CameraPlaybackWindow?> stepNextBlock() {
    final blocks = playableBlocks;
    if (blocks.isEmpty) return Future.value(null);
    final current = _state.currentBlockIndex;
    final int nextIndex;
    if (current != null) {
      nextIndex = (current + 1).clamp(0, blocks.length - 1);
    } else if (_state.activeWindow != null) {
      final absUs =
          _state.activeWindow!.fromUs + _state.currentPosition.inMicroseconds;
      nextIndex =
          _findFirstBlockIndexAfter(blocks, absUs) ?? (blocks.length - 1);
    } else {
      nextIndex = 0;
    }
    return playFrom(blocks[nextIndex].startAt);
  }

  /// Jumps to the first playable block starting at or after [atUtc].
  Future<CameraPlaybackWindow?> jumpToNextRecordedAfter(DateTime atUtc) {
    final next = _findFirstBlockAfter(
      playableBlocks,
      atUtc.toUtc().microsecondsSinceEpoch,
    );
    if (next == null) return Future.value(null);
    return playFrom(next.startAt);
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _generation++;
    _clipsGeneration++;
    _playbackGeneration++;
    _searchGeneration++;
    super.dispose();
  }

  ({int fromUs, int toUs}) _currentDayBoundsUs() {
    final coverage = _state.coverage;
    if (coverage != null && coverage.toUs > coverage.fromUs) {
      return (fromUs: coverage.fromUs, toUs: coverage.toUs);
    }
    final dayStart = _state.selectedDay;
    final dayEnd = DateTime(dayStart.year, dayStart.month, dayStart.day + 1);
    return (
      fromUs: dayStart.toUtc().microsecondsSinceEpoch,
      toUs: dayEnd.toUtc().microsecondsSinceEpoch,
    );
  }

  int _computePreRollStartUs({required int startUs, required int dayStartUs}) {
    final candidate = startUs >= dayStartUs
        ? math.max(startUs - _eventClipPreRollUs, dayStartUs)
        : math.max(startUs - _eventClipPreRollUs, 0);
    if (_findGapAt(candidate) != null && _findGapAt(startUs) == null) {
      return startUs;
    }
    return candidate;
  }

  static CameraDetectionCategory _reconcileCategoryForMode(
    CameraDetectionMode mode,
    CameraDetectionCategory category,
  ) {
    if (category == CameraDetectionCategory.all) return category;
    if (mode == CameraDetectionMode.smart && !category.isSmart) {
      return CameraDetectionCategory.all;
    }
    if (mode == CameraDetectionMode.basic && category.isSmart) {
      return CameraDetectionCategory.all;
    }
    return category;
  }

  static CameraDetectionMode _reconcileModeForCategory(
    CameraDetectionCategory category,
    CameraDetectionMode mode,
  ) {
    if (category == CameraDetectionCategory.all) return mode;
    if (category.isSmart && mode == CameraDetectionMode.basic) {
      return CameraDetectionMode.smart;
    }
    if (!category.isSmart && mode == CameraDetectionMode.smart) {
      return CameraDetectionMode.basic;
    }
    return mode;
  }

  static String? _normalizeObjectClass(String? raw) {
    final trimmed = raw?.trim().toLowerCase();
    if (trimmed == null || trimmed.isEmpty || trimmed == 'all') return null;
    return trimmed;
  }

  ({int fromUs, int toUs}) _computeWindowBounds(int fromUs) {
    final maxToUs = fromUs + maxPlaybackWindowDuration.inMicroseconds;
    final coverageEndUs = _state.coverage?.toUs;
    final toUs = (coverageEndUs != null && coverageEndUs > fromUs)
        ? (maxToUs < coverageEndUs ? maxToUs : coverageEndUs)
        : maxToUs;
    return (fromUs: fromUs, toUs: toUs);
  }

  CameraTimelineGap? _findGapAt(int targetUs) {
    final gaps = _state.coverage?.gaps ?? const <CameraTimelineGap>[];
    for (final gap in gaps) {
      if (targetUs >= gap.startUs && targetUs < gap.endUs) return gap;
    }
    return null;
  }

  int? _findPlayableBlockIndexAt(
    List<CameraTimelineBlock> blocks,
    int targetUs,
  ) {
    for (var i = 0; i < blocks.length; i++) {
      final block = blocks[i];
      if (targetUs >= block.timelineStartUs && targetUs < block.timelineEndUs) {
        return i;
      }
    }
    return null;
  }

  void _clearPrefetch() {
    _prefetchedWindow = null;
    _prefetchedAfter = null;
    _prefetchingFromUs = null;
  }

  void _syncPlaybackPosition(Duration currentOffset) {
    final active = _state.activeWindow;
    if (active == null) return;
    final clampedOffset = currentOffset < Duration.zero
        ? Duration.zero
        : currentOffset;
    final absUs = active.fromUs + clampedOffset.inMicroseconds;
    final nextBlockIndex = _findPlayableBlockIndexAt(playableBlocks, absUs);
    final blockChanged = nextBlockIndex != _state.currentBlockIndex;
    final nextState = _state.copyWith(
      currentPosition: clampedOffset,
      currentBlockIndex: nextBlockIndex,
      clearCurrentBlockIndex: nextBlockIndex == null,
    );
    if (blockChanged) {
      _setState(nextState);
    } else {
      _state = nextState;
    }
  }

  int? _findLastBlockIndexBefore(
    List<CameraTimelineBlock> blocks,
    int targetUs,
  ) {
    for (var i = blocks.length - 1; i >= 0; i--) {
      if (blocks[i].timelineStartUs < targetUs) return i;
    }
    return null;
  }

  int? _findFirstBlockIndexAfter(
    List<CameraTimelineBlock> blocks,
    int targetUs,
  ) {
    for (var i = 0; i < blocks.length; i++) {
      if (blocks[i].timelineStartUs > targetUs) return i;
    }
    return null;
  }

  CameraTimelineBlock? _findFirstBlockAfter(
    List<CameraTimelineBlock> blocks,
    int targetUs,
  ) {
    for (final block in blocks) {
      if (block.timelineStartUs >= targetUs) return block;
    }
    return null;
  }

  static DateTime _localMidnight(DateTime value) {
    final local = value.toLocal();
    return DateTime(local.year, local.month, local.day);
  }

  bool _isCurrent(int gen) => !_disposed && _generation == gen;

  bool _isClipsCurrent(int gen) => !_disposed && _clipsGeneration == gen;

  bool _isPlaybackCurrent(int gen) => !_disposed && _playbackGeneration == gen;

  bool _isSearchCurrent(int gen) => !_disposed && _searchGeneration == gen;

  void _setState(CameraRecordingsState next) {
    _state = next;
    if (!_disposed) {
      notifyListeners();
    }
  }
}
