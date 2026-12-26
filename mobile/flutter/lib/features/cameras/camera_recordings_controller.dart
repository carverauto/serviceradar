import 'package:material_ui/material_ui.dart';

import 'camera_api.dart';
import 'camera_models.dart';

/// Maximum duration of a single mobile HLS playback ticket window.
const Duration maxPlaybackWindowDuration = Duration(minutes: 10);

/// Lead time before window end when the next playback window is prefetched.
const Duration playbackPrefetchLeadTime = Duration(seconds: 60);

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
    );
  }
}

/// Manages local-day timeline coverage, bounded HLS playback windows, window
/// prefetching, silent ticket renewal, and gap/block navigation.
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
  bool _renewing = false;
  int _generation = 0;
  int _playbackGeneration = 0;
  bool _disposed = false;
  String? _activeStreamProfileId;

  List<CameraTimelineBlock> get playableBlocks {
    final blocks = _state.coverage?.blocks ?? const <CameraTimelineBlock>[];
    final playable = blocks.where((b) => b.playable).toList()
      ..sort((a, b) => a.timelineStartUs.compareTo(b.timelineStartUs));
    return playable;
  }

  /// Loads coverage for the local calendar day `[00:00, 24:00)`.
  Future<void> loadDay(DateTime localDay, {String? streamProfileId}) async {
    if (_disposed) return;
    final dayStart = _localMidnight(localDay);
    final dayEnd = DateTime(dayStart.year, dayStart.month, dayStart.day + 1);
    final fromUs = dayStart.toUtc().microsecondsSinceEpoch;
    final toUs = dayEnd.toUtc().microsecondsSinceEpoch;
    final gen = ++_generation;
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
      ),
    );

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

  /// Opens a playback window starting at [targetUtc] capped at 10 minutes.
  ///
  /// If [targetUtc] falls inside a gap, records [CameraRecordingsState.gapNotice]
  /// and [CameraRecordingsState.nextRecordedAfterGap].
  Future<CameraPlaybackWindow?> playFrom(
    DateTime targetUtc, {
    String? streamProfileId,
  }) async {
    if (_disposed) return null;
    final profileId = streamProfileId ?? _activeStreamProfileId;
    _activeStreamProfileId = profileId;
    final utc = targetUtc.toUtc();
    final targetUs = utc.microsecondsSinceEpoch;
    final blocks = playableBlocks;
    final gen = ++_playbackGeneration;
    _clearPrefetch();
    if (_state.activeWindow != null) {
      _setState(
        _state.copyWith(
          clearActiveWindow: true,
          clearCurrentBlockIndex: true,
          currentPosition: Duration.zero,
          isPlaying: false,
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
        ),
      );
      return null;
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
    if ((identical(_prefetchedAfter, active) &&
            _prefetchedWindow?.fromUs == nextFromUs) ||
        _prefetchingFromUs == nextFromUs) {
      return;
    }

    final bounds = _computeWindowBounds(nextFromUs);
    if (bounds.toUs <= bounds.fromUs) return;

    final gen = _playbackGeneration;
    _prefetchingFromUs = nextFromUs;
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
    _setState(
      _state.copyWith(
        activeWindow: next,
        playlistUri: next.resolvePlaylistUri(baseUri),
        currentBlockIndex: nextBlockIndex,
        clearCurrentBlockIndex: nextBlockIndex == null,
        currentPosition: Duration.zero,
        isPlaying: true,
        clearGapNotice: true,
      ),
    );
    return true;
  }

  /// Silently renews an expired playback ticket at [resumeAtUtc] without
  /// surfacing an error to the user.
  Future<CameraPlaybackWindow?> renewExpiredTicket(DateTime resumeAtUtc) async {
    if (_disposed || _renewing) return null;
    _renewing = true;
    final gen = _playbackGeneration;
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
        ),
      );
      return window;
    } on Object {
      // Silent renewal never replaces active playback state with an error.
      return null;
    } finally {
      _renewing = false;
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
    _playbackGeneration++;
    super.dispose();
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

  bool _isPlaybackCurrent(int gen) => !_disposed && _playbackGeneration == gen;

  void _setState(CameraRecordingsState next) {
    _state = next;
    if (!_disposed) {
      notifyListeners();
    }
  }
}
