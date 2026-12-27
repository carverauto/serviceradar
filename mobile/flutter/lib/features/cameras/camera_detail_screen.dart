import 'dart:async';
import 'dart:typed_data';

import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/bootstrap.dart';
import '../../core/queries/query_builder.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/shift_chrome.dart';
import '../../widgets/shift_states.dart';
import 'camera_api.dart';
import 'camera_controls.dart';
import 'camera_detection_overlay.dart';
import 'camera_fullscreen_page.dart';
import 'camera_hls_player.dart';
import 'camera_live_controller.dart';
import 'camera_models.dart';
import 'camera_network_metering.dart';
import 'camera_playback_scrubber.dart';
import 'camera_pip_controller.dart';
import 'camera_ptz_controller.dart';
import 'camera_recordings_controller.dart';
import 'camera_recordings_timeline.dart';
import 'camera_snapshot_queue.dart';

/// Shift camera detail screen matching `camera-light.png` and
/// `camera-rec-light.png` (no Material AppBar).
class CameraDetailScreen extends StatefulWidget {
  const CameraDetailScreen({
    super.key,
    required this.camera,
    required this.api,
    required this.snapshotQueue,
    required this.baseUri,
    this.bootstrap,
    this.liveRegistry,
    this.peerFactory,
    this.hlsPlayerFactory,
    required this.pipController,
    this.isMeteredNetwork = isActiveNetworkMetered,
    this.now,
    this.isStarred = false,
    this.onToggleStar,
    this.initialSearchHit,
    this.isAppLocked,
    this.waitUntilUnlocked,
  });

  final CameraSource camera;
  final CameraApi api;
  final CameraSnapshotQueue snapshotQueue;
  final Uri baseUri;
  final BootstrapInfo? bootstrap;
  final CameraLiveSessionRegistry? liveRegistry;
  final CameraWebRtcPeerFactory? peerFactory;
  final CameraHlsPlayerFactory? hlsPlayerFactory;
  final CameraPipController pipController;
  final FutureOr<bool> Function() isMeteredNetwork;
  final DateTime? now;
  final bool isStarred;
  final ValueChanged<bool>? onToggleStar;
  final CameraSemanticSearchHit? initialSearchHit;
  final bool Function()? isAppLocked;
  final Future<void> Function()? waitUntilUnlocked;

  @override
  State<CameraDetailScreen> createState() => _CameraDetailScreenState();
}

class _CameraDetailScreenState extends State<CameraDetailScreen>
    with WidgetsBindingObserver {
  static const int _maxTicketRenewalsWithoutPlayback = 2;

  late final CameraLiveController _liveController;
  late final CameraRecordingsController _recordingsController;
  late final CameraPtzController _ptzController;
  late final CameraHlsPlayerFactory _hlsFactory;
  late final CameraPipController _pipController;
  final _DetailUiNotifier _uiNotifier = _DetailUiNotifier();
  late final Listenable _fullscreenListenable;

  CameraHlsPlayer? _hlsPlayer;
  Uri? _activePlaylistUri;
  bool _isRecordingMode = false;
  bool _ptzPanelOpen = false;
  bool _ptzProbed = false;
  int? _renewingTicketGeneration;
  int _ticketRenewalsWithoutPlayback = 0;
  Duration? _playbackSinceRenewal;
  Uri? _failedPlaylistUri;
  bool _isIosPlatform = false;
  bool _pausedByLifecycle = false;
  int _liveStartGeneration = 0;
  bool _isAppInBackground = false;
  int? _nativePipGeneration;
  bool _hasPipSession = false;
  Duration _nativeHlsPosition = Duration.zero;
  bool _nativeHlsPlaying = false;
  bool _nativeHlsPlayIntent = false;
  CameraHlsPlayer? _seekingPlayer;
  int _pendingSeeks = 0;
  Duration _seekTarget = Duration.zero;
  Future<bool> _seekChain = Future<bool>.value(true);
  int _seekRequest = 0;
  bool _pipSyncAwaitingUnlock = false;
  Duration? _pendingDartHlsPosition;
  bool _isHlsPlayerReady = false;
  int? _inlineHlsResumeDeferredGeneration;
  int? _dartHlsHeldPausedGeneration;
  bool _isFullscreenOpen = false;
  bool _isStarred = false;
  bool _deferredAuxStarted = false;
  int _recordingTransitionGeneration = 0;
  Timer? _deferredAuxTimer;
  String? _selectedStreamProfileId;
  Uint8List? _posterBytes;
  Uri? _lastSyncedPlaylistUri;
  bool _lastSyncedAutoEnter = false;

  bool get _isLiveDisabledByBootstrap {
    final bootstrap = widget.bootstrap;
    if (bootstrap == null) return false;
    final status = bootstrap.features[MobileFeatureId.cameraLiveView.wireName];
    if (status == null) return false;
    return !status.available;
  }

  String get _liveDisabledReason {
    final reason = widget.bootstrap?.featureReason(
      MobileFeatureId.cameraLiveView,
    );
    return switch (reason) {
      FeatureUnavailableReason.permissionRequired =>
        'You do not have permission to view live video.',
      _ => liveOffMessage,
    };
  }

  String? get _recordingProfileId =>
      widget.camera.preferredHighProfileId ?? widget.camera.primaryProfileId;

  bool get _effectiveSupportsPtz {
    if (widget.camera.ptzCapabilities != null) {
      return widget.camera.supportsPtz;
    }
    return _ptzController.isSupported;
  }

  void _maybeProbePtzCapabilities() {
    if (_ptzProbed || widget.camera.ptzCapabilities != null) return;
    if (_isRecordingMode || _isLiveDisabledByBootstrap) return;
    if (_liveController.state.phase == CameraLivePhase.liveOff) return;
    _ptzProbed = true;
    unawaited(_ptzController.prepare(silent: true));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _isIosPlatform = Theme.of(context).platform == TargetPlatform.iOS;
    if (_isIosPlatform) unawaited(_pipController.checkSupport());
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _isStarred = widget.isStarred;
    _hlsFactory = widget.hlsPlayerFactory ?? const VideoPlayerHlsFactory();
    _pipController = widget.pipController;
    _pipController
      ..addListener(_onPipControllerChanged)
      ..addEventListener(_onPipEvent);
    _liveController = CameraLiveController(
      api: widget.api,
      cameraSourceId: widget.camera.id,
      peerFactory: widget.peerFactory,
      registry: widget.liveRegistry,
    )..addListener(_onControllersChanged);
    _recordingsController = CameraRecordingsController(
      api: widget.api,
      cameraSourceId: widget.camera.id,
      baseUri: widget.baseUri,
      initialDay: widget.initialSearchHit?.bestAt ?? widget.now,
    )..addListener(_onControllersChanged);
    _ptzController = CameraPtzController(
      api: widget.api,
      cameraSourceId: widget.camera.id,
      initialCapabilities: widget.camera.ptzCapabilities,
    )..addListener(_onControllersChanged);
    _fullscreenListenable = Listenable.merge([
      _liveController,
      _recordingsController,
      _ptzController,
      _pipController,
      _uiNotifier,
    ]);

    _loadPoster();
    final initialHit = widget.initialSearchHit;
    if (initialHit != null) {
      _deferredAuxStarted = true;
      _isRecordingMode = true;
      unawaited(_openInitialSearchHit(initialHit));
    } else if (_isLiveDisabledByBootstrap) {
      _startDeferredAuxLoads();
    } else {
      unawaited(_startLive());
      // Defer timeline, block thumbnails, and PTZ probing until WebRTC live
      // playback connects (matching web's schedule_deferred_timeline_fallback)
      // so signaling requests never contend with 9+ concurrent thumbnail loads.
      _deferredAuxTimer = Timer(
        const Duration(milliseconds: 1500),
        _startDeferredAuxLoads,
      );
    }
  }

  Future<void> _openInitialSearchHit(CameraSemanticSearchHit hit) async {
    await _recordingsController.loadDay(
      hit.bestAt,
      streamProfileId: _recordingProfileId,
    );
    if (!mounted || !_isRecordingMode) return;
    await _enterSemanticHit(hit);
  }

  void _startDeferredAuxLoads() {
    if (_deferredAuxStarted || !mounted) return;
    _deferredAuxStarted = true;
    _deferredAuxTimer?.cancel();
    _deferredAuxTimer = null;
    unawaited(
      _recordingsController.loadDay(
        widget.now ?? DateTime.now(),
        streamProfileId: _recordingProfileId,
      ),
    );
    if (!_isLiveDisabledByBootstrap) {
      _maybeProbePtzCapabilities();
    }
  }

  @override
  void didUpdateWidget(covariant CameraDetailScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isStarred != widget.isStarred) {
      _isStarred = widget.isStarred;
    }
  }

  void _toggleStar() {
    final next = !_isStarred;
    setState(() => _isStarred = next);
    widget.onToggleStar?.call(next);
  }

  @override
  void dispose() {
    _deferredAuxTimer?.cancel();
    _deferredAuxTimer = null;
    WidgetsBinding.instance.removeObserver(this);
    _pipController
      ..removeListener(_onPipControllerChanged)
      ..removeEventListener(_onPipEvent);
    if (_pipController.isPipActiveOrEntering) {
      unawaited(_pipController.exitPiP());
    }
    if (!_isIosPlatform) {
      unawaited(
        _pipController.updatePlaybackContext(null, autoEnterAllowed: false),
      );
    }
    _disposeHlsPlayer();
    _liveController
      ..removeListener(_onControllersChanged)
      ..dispose();
    _recordingsController
      ..removeListener(_onControllersChanged)
      ..dispose();
    _ptzController
      ..removeListener(_onControllersChanged)
      ..dispose();
    _uiNotifier.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      _liveStartGeneration++;
      _isAppInBackground = true;
      unawaited(_ptzController.release());
      if (_pipController.isPipActiveOrEntering) {
        return;
      }
      _stopPlaybackForBackground();
    } else if (state == AppLifecycleState.resumed) {
      _isAppInBackground = false;
      _holdLiveAudioWhileLocked();
      _holdInlineHlsWhileLocked();
      _consumeDeferredInlineHls();
      _syncPipContext();
      if (_pausedByLifecycle) {
        _pausedByLifecycle = false;
        if (!_isRecordingMode && !_isLiveDisabledByBootstrap) {
          _maybeProbePtzCapabilities();
          unawaited(_startLive());
        }
      }
    }
  }

  void _onPipControllerChanged() {
    if (!mounted) return;
    _notifyDetailChanged();
  }

  void _stopPlaybackForBackground() {
    _pausedByLifecycle = true;
    unawaited(_liveController.onBackground());
    final player = _hlsPlayer;
    if (player != null && player.isPlaying) {
      unawaited(player.pause());
    }
  }

  void _onPipEvent(CameraPipEvent event) {
    if (!mounted) return;
    final followsNativeHls = _isNativeExternalPipActive && _isRecordingMode;
    final eventPlaylist = event.playlistUri;
    final describesActiveWindow =
        eventPlaylist != null &&
        eventPlaylist ==
            (_activePlaylistUri ?? _recordingsController.state.playlistUri);
    final nativePosition = describesActiveWindow ? event.position : null;
    final nativePlayIntent = event.playIntent;
    if (followsNativeHls && describesActiveWindow && nativePlayIntent != null) {
      _nativeHlsPlayIntent = nativePlayIntent;
    }
    switch (event.type) {
      case CameraPipEventType.active:
        _hasPipSession = true;
        _nativePipGeneration = event.inPipWindow
            ? null
            : _recordingTransitionGeneration;
        if (event.inPipWindow) {
          Navigator.of(context).popUntil((route) => route is! PopupRoute);
        }
        if (!event.inPipWindow && _isRecordingMode) {
          _nativeHlsPosition = _hlsPlayer?.position ?? Duration.zero;
          _nativeHlsPlaying = _hlsPlayer?.isPlaying ?? false;
          _nativeHlsPlayIntent = _nativeHlsPlaying;
          if (_nativeHlsPlaying) {
            unawaited(_hlsPlayer!.pause());
          }
        }
      case CameraPipEventType.restored:
        _hasPipSession = false;
        _nativePipGeneration = null;
        if (followsNativeHls) {
          _handOffNativeHls(nativePosition, play: _nativeHlsPlayIntent);
        } else {
          _holdLiveAudioWhileLocked();
          _holdInlineHlsWhileLocked();
        }
        _pausedByLifecycle = false;
      case CameraPipEventType.stopped:
        final endedSession = _hasPipSession;
        final stoppedGeneration =
            _nativePipGeneration ?? _recordingTransitionGeneration;
        _hasPipSession = false;
        _nativePipGeneration = null;
        if (_isRecordingMode &&
            endedSession &&
            stoppedGeneration == _recordingTransitionGeneration) {
          _dartHlsHeldPausedGeneration = _recordingTransitionGeneration;
        }
        if (followsNativeHls) _handOffNativeHls(nativePosition, play: false);
        _holdLiveAudioWhileLocked();
        if (_isAppInBackground) {
          _stopPlaybackForBackground();
        }
      case CameraPipEventType.progress:
        if (!followsNativeHls || !describesActiveWindow) return;
        final position = event.position;
        _nativeHlsPlaying = event.isPlaying ?? _nativeHlsPlaying;
        if (position != null) {
          if (event.isPlaying ?? false) _notePlaybackProgress(position);
          _nativeHlsPosition = position;
          unawaited(_recordingsController.prefetchNextWindowIfNeeded(position));
        }
      case CameraPipEventType.ended:
        if (followsNativeHls && describesActiveWindow) {
          _nativeHlsPlaying = false;
          _nativeHlsPosition = event.position ?? _nativeHlsPosition;
          unawaited(_advanceAtWindowEnd(_nativeHlsPosition));
        }
      case CameraPipEventType.failed:
        if (!followsNativeHls || !describesActiveWindow) return;
        final position = event.position;
        if (position != null) _nativeHlsPosition = position;
        _nativeHlsPlaying = false;
        if (event.isAuthError) {
          unawaited(_renewExpiredTicket());
        } else {
          _markRecordingFailed();
        }
    }
    _notifyDetailChanged();
  }

  bool _canEnterPip(BuildContext context) =>
      Theme.of(context).platform == TargetPlatform.iOS &&
      _pipController.isSupported &&
      _pipController.phase == CameraPipPhase.inactive &&
      _pipEntryContext() != null;

  CameraPipPlaybackContext? _pipEntryContext() =>
      _isRecordingMode &&
          (_pendingDartHlsPosition != null || _isSeekPending || _renewingTicket)
      ? null
      : _currentPipContext();

  bool get _isSeekPending =>
      _seekingPlayer != null && identical(_seekingPlayer, _hlsPlayer);

  bool get _isNativeExternalPipActive =>
      _nativePipGeneration == _recordingTransitionGeneration;

  Duration get _recordingPosition => _isNativeExternalPipActive
      ? _nativeHlsPosition
      : _pendingDartHlsPosition ?? _hlsPlayer?.position ?? Duration.zero;

  bool get _isRecordingPlaying => _isNativeExternalPipActive
      ? _nativeHlsPlaying
      : _hlsPlayer?.isPlaying ?? false;

  bool get _isBackgroundedOutsidePip =>
      _isAppInBackground && !_pipController.isInPipWindow;

  bool get _canStartDartHls =>
      !_isNativeExternalPipActive && !_isBackgroundedOutsidePip;

  bool get _isInlineHlsDeferred =>
      _isBackgroundedOutsidePip || (widget.isAppLocked?.call() ?? false);

  bool get _isActiveRecordingFailed {
    final uri = _activePlaylistUri ?? _recordingsController.state.playlistUri;
    return uri != null && uri == _failedPlaylistUri;
  }

  bool get _dartHlsControlsLocked =>
      _isActiveRecordingFailed ||
      _renewingTicket ||
      _pendingDartHlsPosition != null ||
      _isNativeExternalPipActive ||
      (_pipController.isPipActiveOrEntering && !_pipController.isInPipWindow);

  bool get _renewingTicket =>
      _renewingTicketGeneration == _recordingTransitionGeneration;

  bool get _isDartHlsHeldPaused =>
      _dartHlsHeldPausedGeneration == _recordingTransitionGeneration;

  void _handOffNativeHls(Duration? position, {required bool play}) {
    _dartHlsHeldPausedGeneration = play ? null : _recordingTransitionGeneration;
    _pendingDartHlsPosition = position ?? _nativeHlsPosition;
    _resumeInlineHls();
  }

  void _holdLiveAudioWhileLocked() {
    if (_liveController.audioMuted || !(widget.isAppLocked?.call() ?? false)) {
      return;
    }
    unawaited(_liveController.setAudioMuted(true));
  }

  void _holdInlineHlsWhileLocked() {
    final player = _hlsPlayer;
    if (!_isRecordingMode ||
        player == null ||
        !player.isPlaying ||
        !(widget.isAppLocked?.call() ?? false)) {
      return;
    }
    unawaited(player.pause());
    _deferInlineHlsResume();
  }

  void _deferInlineHlsResume() {
    _inlineHlsResumeDeferredGeneration = _recordingTransitionGeneration;
    final waitUntilUnlocked = widget.waitUntilUnlocked;
    if (waitUntilUnlocked == null || !(widget.isAppLocked?.call() ?? false)) {
      return;
    }
    unawaited(
      waitUntilUnlocked().then((_) {
        if (mounted && !_isAppInBackground) _consumeDeferredInlineHls();
      }),
    );
  }

  void _consumeDeferredInlineHls() {
    if (_inlineHlsResumeDeferredGeneration != _recordingTransitionGeneration) {
      return;
    }
    _inlineHlsResumeDeferredGeneration = null;
    _resumeInlineHls();
  }

  void _resumeInlineHls() {
    if (!_isRecordingMode || _renewingTicket) return;
    if (_isInlineHlsDeferred) {
      _deferInlineHlsResume();
      return;
    }
    final player = _hlsPlayer;
    final uri = _activePlaylistUri ?? _recordingsController.state.playlistUri;
    if (uri == null || _isActiveRecordingFailed) return;
    if (player == null) {
      unawaited(_attachHlsPlayer(uri, resumeAt: _pendingDartHlsPosition));
      return;
    }
    if (player.hasError && player.isAuthError) {
      unawaited(_renewExpiredTicket());
    } else if (player.hasError) {
      unawaited(_attachHlsPlayer(uri, resumeAt: _pendingDartHlsPosition));
    } else if (_isHlsPlayerReady) {
      unawaited(_resumeDartHls(player));
    }
  }

  CameraPipPlaybackContext? _currentPipContext() {
    if (_isRecordingMode) {
      final uri = _activePlaylistUri ?? _recordingsController.state.playlistUri;
      if (uri == null || _isActiveRecordingFailed) return null;
      if (_isNativeExternalPipActive) {
        return CameraPipPlaybackContext(
          mode: CameraPipMode.hls,
          playlistUri: uri,
          position: _nativeHlsPosition,
        );
      }
      final player = _hlsPlayer;
      if (player == null) return null;
      final failed =
          player.hasError && !(player.isAuthError && _renewingTicket);
      if (player.isInitialized && !failed) {
        return CameraPipPlaybackContext(
          mode: CameraPipMode.hls,
          playlistUri: uri,
          position: player.position,
          isPlaying: player.isPlaying,
        );
      }
      final replacingDuringPip =
          _pipController.isPipActiveOrEntering && !failed;
      return replacingDuringPip
          ? CameraPipPlaybackContext(mode: CameraPipMode.hls, playlistUri: uri)
          : null;
    }
    final liveState = _liveController.state;
    final peer = liveState.peer;
    if (_isLiveDisabledByBootstrap ||
        liveState.phase != CameraLivePhase.live ||
        peer == null) {
      return null;
    }
    final textureId = peer is PipVideoSource
        ? (peer as PipVideoSource).videoTextureId
        : null;
    return CameraPipPlaybackContext(
      mode: CameraPipMode.webrtc,
      textureId: textureId,
    );
  }

  void _syncPipContext() {
    final ctx = _currentPipContext();
    if (ctx == null && _pipController.isPipActiveOrEntering) {
      unawaited(_pipController.exitPiP());
    }
    if (_isIosPlatform) {
      final uri =
          ctx?.mode == CameraPipMode.hls && _pipController.isPipActiveOrEntering
          ? ctx!.playlistUri
          : null;
      if (uri == _lastSyncedPlaylistUri) return;
      _lastSyncedPlaylistUri = uri;
      if (uri != null) unawaited(_pipController.updatePlaybackContext(ctx));
      return;
    }
    final locked = widget.isAppLocked?.call() ?? false;
    if (locked) _resyncPipAfterUnlock();
    final autoEnter =
        !locked &&
        ctx != null &&
        (ctx.mode == CameraPipMode.webrtc || ctx.isPlaying);
    if (_lastSyncedAutoEnter == autoEnter) return;
    _lastSyncedAutoEnter = autoEnter;
    unawaited(
      _pipController.updatePlaybackContext(null, autoEnterAllowed: autoEnter),
    );
  }

  void _resyncPipAfterUnlock() {
    final waitUntilUnlocked = widget.waitUntilUnlocked;
    if (waitUntilUnlocked == null || _pipSyncAwaitingUnlock) return;
    _pipSyncAwaitingUnlock = true;
    unawaited(
      waitUntilUnlocked().then((_) {
        _pipSyncAwaitingUnlock = false;
        if (mounted) _syncPipContext();
      }),
    );
  }

  Future<void> _enterPip() async {
    final ctx = _pipEntryContext();
    if (ctx == null) return;
    _lastSyncedPlaylistUri = ctx.playlistUri;
    await _pipController.enterPiP(ctx);
  }

  void _onControllersChanged() {
    if (!mounted) return;
    if (!_deferredAuxStarted) {
      final liveState = _liveController.state;
      if (liveState.phase == CameraLivePhase.live ||
          liveState.hasFirstFrame ||
          liveState.phase == CameraLivePhase.liveOff ||
          liveState.phase == CameraLivePhase.ended) {
        _startDeferredAuxLoads();
      }
    }
    final uri = _recordingsController.state.playlistUri;
    if (uri == null) {
      _disposeHlsPlayer();
    } else if (_isRecordingMode && uri != _activePlaylistUri) {
      unawaited(_attachHlsPlayer(uri));
    }
    _syncPipContext();
    setState(() {});
  }

  void _notifyDetailChanged() {
    _syncPipContext();
    _uiNotifier.ping();
    if (mounted) setState(() {});
  }

  void _loadPoster() {
    final cached = widget.snapshotQueue.cachedSnapshot(widget.camera.id);
    if (cached != null) {
      _posterBytes = cached.bytes;
      return;
    }
    final camId = widget.camera.id;
    widget.snapshotQueue.requestSnapshot(camId).then((res) {
      if (!mounted || widget.camera.id != camId) return;
      if (res is CameraSnapshotImage) {
        _posterBytes = res.bytes;
        _notifyDetailChanged();
      }
    });
  }

  String get _qualityLabel {
    final selectedId = _selectedStreamProfileId;
    if (selectedId == null) return 'Auto';
    for (final profile in widget.camera.streamProfiles) {
      if (profile.id == selectedId) return profile.shortQualityLabel;
    }
    return 'Auto';
  }

  Future<void> _selectStreamProfile(String? profileId) async {
    if (_selectedStreamProfileId == profileId) return;
    _selectedStreamProfileId = profileId;
    _notifyDetailChanged();
    if (!_isRecordingMode && !_isLiveDisabledByBootstrap) {
      final generation = ++_liveStartGeneration;
      await _liveController.stop(reason: 'profile_switched');
      if (!mounted || generation != _liveStartGeneration) return;
      await _startLive();
    }
  }

  void _togglePtzPanel() {
    final next = !_ptzPanelOpen;
    _ptzPanelOpen = next;
    _notifyDetailChanged();
    if (next) {
      unawaited(_ptzController.prepare());
    } else {
      unawaited(_ptzController.stopMove());
    }
  }

  Future<void> _openFullscreen() async {
    _isFullscreenOpen = true;
    _notifyDetailChanged();
    try {
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          fullscreenDialog: true,
          builder: (routeContext) => CameraFullscreenPage(
            camera: widget.camera,
            listenable: _fullscreenListenable,
            ptzController: _ptzController,
            buildVideoStage: (ctx) =>
                _buildVideoStage(ShiftPalette.of(ctx), _liveController.state),
            isRecordingMode: () => _isRecordingMode,
            statusBadgeLabel: () => _isRecordingMode
                ? _formatRecordedTimestamp()
                : (_isLiveDisabledByBootstrap ||
                      _liveController.state.phase == CameraLivePhase.liveOff)
                ? 'Live off'
                : _liveController.state.statusLabel,
            isLiveActive: () =>
                !_isLiveDisabledByBootstrap &&
                _liveController.state.phase == CameraLivePhase.live,
            qualityLabel: () => _qualityLabel,
            selectedProfileId: () => _selectedStreamProfileId,
            onSelectProfile: (id) => unawaited(_selectStreamProfile(id)),
            isPlayingRecording: () => _isRecordingPlaying,
            onPreviousBlock: () => unawaited(_stepPrevious()),
            onBack10: () =>
                unawaited(_seekRelative(const Duration(seconds: -10))),
            onTogglePlay: () => unawaited(_togglePlayPause()),
            onForward10: () =>
                unawaited(_seekRelative(const Duration(seconds: 10))),
            onNextBlock: () => unawaited(_stepNext()),
            onBackToLive: () => unawaited(_backToLive()),
            showOverlays: () => _recordingsController.state.showOverlays,
            onToggleOverlays: _recordingsController.toggleOverlays,
            activeWindow: () => _recordingsController.state.activeWindow,
            playbackPosition: () => _recordingPosition,
            playbackDuration: () => _hlsPlayer?.duration,
            activeWindowMarkers: () =>
                _recordingsController.activeWindowMarkers,
            onSeek: (pos) => unawaited(_seekTo(pos)),
            initialPtzVisible: _ptzPanelOpen,
            canEnterPip: () => _canEnterPip(context),
            onEnterPip: () => unawaited(_enterPip()),
            isInPipWindow: () => _pipController.isInPipWindow,
          ),
        ),
      );
    } finally {
      _isFullscreenOpen = false;
      if (mounted) _notifyDetailChanged();
    }
  }

  Future<void> _startLive() async {
    final generation = ++_liveStartGeneration;
    final probe = widget.isMeteredNetwork();
    final isMetered = probe is bool ? probe : await probe;
    if (!mounted ||
        _isRecordingMode ||
        _pausedByLifecycle ||
        generation != _liveStartGeneration) {
      return;
    }
    final autoHighProfileId = (!isMetered && _selectedStreamProfileId == null)
        ? widget.camera.preferredHighProfileId
        : null;
    await _liveController.start(
      tileWidth: 1280,
      tileHeight: 720,
      isMetered: isMetered,
      fallbackProfileId: widget.camera.primaryProfileId,
      preferredProfileId: _selectedStreamProfileId ?? autoHighProfileId,
    );
  }

  Future<void> _enterRecordedMode(DateTime targetUtc) async {
    final transitionGen = _beginRecordingTransition();
    _isRecordingMode = true;
    _ptzPanelOpen = false;
    _notifyDetailChanged();
    unawaited(_ptzController.release());
    await _liveController.stop(reason: 'switched_to_recording');
    if (!mounted ||
        !_isRecordingMode ||
        transitionGen != _recordingTransitionGeneration) {
      return;
    }
    final window = await _recordingsController.playFrom(
      targetUtc,
      streamProfileId: _recordingProfileId,
    );
    if (!mounted ||
        window == null ||
        !_isRecordingMode ||
        transitionGen != _recordingTransitionGeneration) {
      return;
    }
    final uri = _recordingsController.state.playlistUri;
    if (uri != null && uri != _activePlaylistUri) {
      await _attachHlsPlayer(uri);
    }
  }

  Future<void> _enterClip(CameraEventClip clip) async {
    final transitionGen = _beginRecordingTransition();
    _isRecordingMode = true;
    _ptzPanelOpen = false;
    _notifyDetailChanged();
    unawaited(_ptzController.release());
    await _liveController.stop(reason: 'switched_to_recording');
    if (!mounted ||
        !_isRecordingMode ||
        transitionGen != _recordingTransitionGeneration) {
      return;
    }
    final window = await _recordingsController.playClip(clip);
    if (!mounted ||
        window == null ||
        !_isRecordingMode ||
        transitionGen != _recordingTransitionGeneration) {
      return;
    }
    final uri = _recordingsController.state.playlistUri;
    if (uri != null && uri != _activePlaylistUri) {
      await _attachHlsPlayer(uri);
    }
  }

  Future<void> _enterSemanticHit(CameraSemanticSearchHit hit) async {
    final transitionGen = _beginRecordingTransition();
    _isRecordingMode = true;
    _ptzPanelOpen = false;
    _notifyDetailChanged();
    unawaited(_ptzController.release());
    await _liveController.stop(reason: 'switched_to_recording');
    if (!mounted ||
        !_isRecordingMode ||
        transitionGen != _recordingTransitionGeneration) {
      return;
    }
    final window = await _recordingsController.playSemanticHit(hit);
    if (!mounted ||
        window == null ||
        !_isRecordingMode ||
        transitionGen != _recordingTransitionGeneration) {
      return;
    }
    final uri = _recordingsController.state.playlistUri;
    if (uri != null && uri != _activePlaylistUri) {
      await _attachHlsPlayer(uri);
    }
  }

  Future<void> _jumpToNextAfter(DateTime atUtc) async {
    final transitionGen = _beginRecordingTransition();
    _isRecordingMode = true;
    _ptzPanelOpen = false;
    _notifyDetailChanged();
    unawaited(_ptzController.release());
    await _liveController.stop(reason: 'switched_to_recording');
    if (!mounted ||
        !_isRecordingMode ||
        transitionGen != _recordingTransitionGeneration) {
      return;
    }
    final window = await _recordingsController.jumpToNextRecordedAfter(atUtc);
    if (!mounted ||
        window == null ||
        !_isRecordingMode ||
        transitionGen != _recordingTransitionGeneration) {
      return;
    }
    final uri = _recordingsController.state.playlistUri;
    if (uri != null && uri != _activePlaylistUri) {
      await _attachHlsPlayer(uri);
    }
  }

  void _selectRecordingDay(DateTime day) {
    _beginRecordingTransition();
    unawaited(
      _recordingsController.loadDay(day, streamProfileId: _recordingProfileId),
    );
  }

  Future<void> _backToLive() async {
    _beginRecordingTransition();
    _recordingsController.stopPlayback();
    _disposeHlsPlayer();
    _isRecordingMode = false;
    _activePlaylistUri = null;
    _notifyDetailChanged();
    if (!_isLiveDisabledByBootstrap) {
      _maybeProbePtzCapabilities();
      await _startLive();
    }
  }

  Future<void> _attachHlsPlayer(Uri playlistUri, {Duration? resumeAt}) async {
    final isNewPlaylist = playlistUri != _activePlaylistUri;
    _disposeHlsPlayer();
    _activePlaylistUri = playlistUri;
    _pendingDartHlsPosition = resumeAt;
    if (isNewPlaylist) _nativeHlsPosition = Duration.zero;
    if (_isInlineHlsDeferred) {
      _deferInlineHlsResume();
      return;
    }
    final player = _hlsFactory.create(playlistUri);
    _hlsPlayer = player;
    player.onStateChanged = () => _handleHlsStateChanged(player);
    try {
      await player.initialize();
      if (!mounted || _hlsPlayer != player) return;
      _isHlsPlayerReady = true;
      if (_isNativeExternalPipActive) {
        _notifyDetailChanged();
        return;
      }
    } on Object {
      _handleHlsFailure(player);
      return;
    }
    await _resumeDartHls(player);
  }

  Future<void> _resumeDartHls(CameraHlsPlayer player) async {
    if (_isActiveRecordingFailed || _renewingTicket) return;
    if (_isInlineHlsDeferred) {
      _deferInlineHlsResume();
      return;
    }
    try {
      final resumeAt = _pendingDartHlsPosition;
      if (resumeAt != null && resumeAt != player.position) {
        await player.seekTo(resumeAt);
        if (!mounted ||
            _hlsPlayer != player ||
            _renewingTicket ||
            _isActiveRecordingFailed) {
          return;
        }
        if (player.hasError) {
          _handleHlsFailure(player);
          return;
        }
      }
      if (_pendingDartHlsPosition == resumeAt) _pendingDartHlsPosition = null;
      if (_isInlineHlsDeferred) {
        _deferInlineHlsResume();
        _notifyDetailChanged();
        return;
      }
      if (!_isDartHlsHeldPaused &&
          _canStartDartHls &&
          !player.isPlaying &&
          !_hasReachedEnd(player)) {
        await player.play();
      }
      if (mounted) _notifyDetailChanged();
    } on Object {
      _handleHlsFailure(player);
    }
  }

  void _handleHlsFailure(CameraHlsPlayer player) {
    if (!mounted || _hlsPlayer != player) return;
    if (_isNativeExternalPipActive) {
      _hlsPlayer = null;
      _isHlsPlayerReady = false;
      player.onStateChanged = null;
      unawaited(player.dispose());
      _notifyDetailChanged();
    } else if (player.isAuthError) {
      unawaited(_renewExpiredTicket());
    } else {
      _pendingDartHlsPosition = null;
      _markRecordingFailed();
    }
  }

  void _handleHlsStateChanged(CameraHlsPlayer player) {
    if (!mounted || _hlsPlayer != player || _isActiveRecordingFailed) return;
    if (_isNativeExternalPipActive) {
      _notifyDetailChanged();
      return;
    }
    if (player.hasError && player.isAuthError) {
      unawaited(_renewExpiredTicket());
      return;
    }
    if (player.isPlaying) _notePlaybackProgress(player.position);
    if (player.isInitialized) {
      if (_hasReachedEnd(player)) {
        unawaited(_advanceAtWindowEnd(player.position));
      } else {
        unawaited(
          _recordingsController.prefetchNextWindowIfNeeded(player.position),
        );
      }
    }
    _notifyDetailChanged();
  }

  Future<void> _advanceAtWindowEnd(Duration position) async {
    if (_isSeekPending || _isActiveRecordingFailed) return;
    if (_recordingsController.activatePrefetchedWindow()) return;
    final active = _recordingsController.state.activeWindow;
    await _recordingsController.prefetchNextWindowIfNeeded(position);
    final player = _hlsPlayer;
    if (!mounted ||
        active == null ||
        _isSeekPending ||
        _isActiveRecordingFailed ||
        !identical(_recordingsController.state.activeWindow, active) ||
        !(_isNativeExternalPipActive
            ? _nativeHlsPosition >= position
            : player != null && _hasReachedEnd(player))) {
      return;
    }
    _recordingsController.activatePrefetchedWindow();
  }

  bool _hasReachedEnd(CameraHlsPlayer player) {
    final duration = player.duration;
    return !player.isPlaying &&
        duration > Duration.zero &&
        player.position >= duration;
  }

  void _notePlaybackProgress(Duration position) {
    final since = _playbackSinceRenewal;
    if (since == null) {
      _playbackSinceRenewal = position;
    } else if (position > since) {
      _ticketRenewalsWithoutPlayback = 0;
    }
  }

  int _beginRecordingTransition() {
    _ticketRenewalsWithoutPlayback = 0;
    _playbackSinceRenewal = null;
    return ++_recordingTransitionGeneration;
  }

  void _markRecordingFailed() {
    _failedPlaylistUri =
        _activePlaylistUri ?? _recordingsController.state.playlistUri;
    final player = _hlsPlayer;
    if (player != null) {
      player.onStateChanged = null;
      if (player.isPlaying) unawaited(player.pause());
    }
    _notifyDetailChanged();
  }

  Future<void> _renewExpiredTicket() async {
    if (_renewingTicket || !_isRecordingMode) return;
    final active = _recordingsController.state.activeWindow;
    if (active == null) return;
    if (_isActiveRecordingFailed) return;
    if (_ticketRenewalsWithoutPlayback >= _maxTicketRenewalsWithoutPlayback) {
      _markRecordingFailed();
      return;
    }
    _ticketRenewalsWithoutPlayback++;
    _playbackSinceRenewal = null;
    final generation = _recordingTransitionGeneration;
    _renewingTicketGeneration = generation;
    try {
      final position = _isNativeExternalPipActive
          ? _nativeHlsPosition
          : _pendingDartHlsPosition ??
                (_isSeekPending ? _seekTarget : _hlsPlayer?.position) ??
                Duration.zero;
      final resumeUs = active.fromUs + position.inMicroseconds;
      final resumeUtc = DateTime.fromMicrosecondsSinceEpoch(
        resumeUs,
        isUtc: true,
      );
      final window = await _recordingsController.renewExpiredTicket(resumeUtc);
      if (window == null &&
          mounted &&
          identical(_recordingsController.state.activeWindow, active)) {
        _markRecordingFailed();
      }
    } finally {
      if (_renewingTicketGeneration == generation) {
        _renewingTicketGeneration = null;
      }
      if (mounted) _notifyDetailChanged();
    }
  }

  void _disposeHlsPlayer() {
    final player = _hlsPlayer;
    _hlsPlayer = null;
    _isHlsPlayerReady = false;
    _pendingDartHlsPosition = null;
    _activePlaylistUri = null;
    if (player != null) {
      player.onStateChanged = null;
      unawaited(player.dispose());
    }
  }

  Future<void> _togglePlayPause() async {
    final player = _hlsPlayer;
    if (player == null || _dartHlsControlsLocked) return;
    if (player.isPlaying) {
      _dartHlsHeldPausedGeneration = _recordingTransitionGeneration;
      await player.pause();
    } else if (_canStartDartHls) {
      _dartHlsHeldPausedGeneration = null;
      await player.play();
    }
    _notifyDetailChanged();
  }

  Future<void> _seekRelative(Duration delta) async {
    final player = _hlsPlayer;
    if (player == null) return;
    final base = _isSeekPending ? _seekTarget : player.position;
    await _seekTo(base + delta);
  }

  Future<void> _seekTo(Duration position) async {
    final player = _hlsPlayer;
    if (player == null || _dartHlsControlsLocked) return;
    final active = _recordingsController.state.activeWindow;
    final maxDuration = player.duration > Duration.zero
        ? player.duration
        : (active?.duration ?? Duration.zero);
    final target = position < Duration.zero
        ? Duration.zero
        : (maxDuration > Duration.zero && position > maxDuration
              ? maxDuration
              : position);
    if (!identical(_seekingPlayer, player)) {
      _seekingPlayer = player;
      _pendingSeeks = 0;
      _seekChain = Future<bool>.value(true);
    }
    _pendingSeeks++;
    _seekTarget = target;
    final request = ++_seekRequest;
    _notifyDetailChanged();
    final seek = _seekChain.then((ok) async {
      if (ok && request != _seekRequest) return true;
      if (!ok ||
          !identical(_hlsPlayer, player) ||
          _isActiveRecordingFailed ||
          _renewingTicket ||
          player.hasError) {
        return false;
      }
      if (_isInlineHlsDeferred) {
        _pendingDartHlsPosition = _seekTarget;
        _deferInlineHlsResume();
        return false;
      }
      await player.seekTo(target);
      return true;
    });
    _seekChain = seek.then((applied) => applied, onError: (Object _) => false);
    var applied = false;
    var failed = false;
    try {
      applied = await seek;
    } on Object {
      failed = true;
    } finally {
      if (identical(_seekingPlayer, player) && --_pendingSeeks == 0) {
        _seekingPlayer = null;
      }
    }
    if (!mounted) return;
    if (failed) _handleHlsFailure(player);
    if (!applied || _hlsPlayer != player || _isSeekPending) {
      _notifyDetailChanged();
      return;
    }
    _handleHlsStateChanged(player);
  }

  Future<void> _stepPrevious() async {
    if (_recordingsController.playableBlocks.isEmpty) return;
    final transitionGen = _beginRecordingTransition();
    final window = await _recordingsController.stepPreviousBlock();
    if (!mounted ||
        window == null ||
        transitionGen != _recordingTransitionGeneration) {
      return;
    }
    _isRecordingMode = true;
    _ptzPanelOpen = false;
    final uri = _recordingsController.state.playlistUri;
    if (uri != null && uri != _activePlaylistUri) {
      unawaited(_attachHlsPlayer(uri));
    }
    _notifyDetailChanged();
    unawaited(_ptzController.release());
    await _liveController.stop(reason: 'switched_to_recording');
  }

  Future<void> _stepNext() async {
    if (_recordingsController.playableBlocks.isEmpty) return;
    final transitionGen = _beginRecordingTransition();
    final window = await _recordingsController.stepNextBlock();
    if (!mounted ||
        window == null ||
        transitionGen != _recordingTransitionGeneration) {
      return;
    }
    _isRecordingMode = true;
    _ptzPanelOpen = false;
    final uri = _recordingsController.state.playlistUri;
    if (uri != null && uri != _activePlaylistUri) {
      unawaited(_attachHlsPlayer(uri));
    }
    _notifyDetailChanged();
    unawaited(_ptzController.release());
    await _liveController.stop(reason: 'switched_to_recording');
  }

  String _formatRecordedTimestamp() {
    final active = _recordingsController.state.activeWindow;
    if (active == null) return 'Recorded clip';
    final posUs = _recordingPosition.inMicroseconds;
    final current = DateTime.fromMicrosecondsSinceEpoch(
      active.fromUs + posUs,
      isUtc: true,
    ).toLocal();
    final todayBase = (widget.now ?? DateTime.now()).toLocal();
    final day = DateTime(current.year, current.month, current.day);
    final diff = calendarDaysBetween(todayBase, day);
    final dayWord = diff == 0
        ? 'today'
        : diff == 1
        ? 'yesterday'
        : DateFormat('MMM d').format(day);
    final time = DateFormat('HH:mm:ss').format(current);
    return 'Recorded $dayWord, $time';
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final liveState = _liveController.state;
    final recState = _recordingsController.state;
    if (_pipController.isInPipWindow && !_isFullscreenOpen) {
      return Scaffold(
        key: const ValueKey<String>('camera_pip_window_stage'),
        backgroundColor: const Color(0xFF0A1114),
        body: Center(
          child: AspectRatio(
            aspectRatio: 16 / 9,
            child: _buildVideoStage(palette, liveState),
          ),
        ),
      );
    }
    final liveDisabled =
        _isLiveDisabledByBootstrap ||
        liveState.phase == CameraLivePhase.liveOff;
    final canEnterPip = _canEnterPip(context);
    final subtitle = [
      if (widget.camera.site?.trim().isNotEmpty == true)
        widget.camera.site!.trim(),
      if (widget.camera.vendor?.trim().isNotEmpty == true)
        widget.camera.vendor!.trim(),
    ].join(' · ');

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: SafeArea(
        bottom: false,
        child: Stack(
          children: <Widget>[
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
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
                      const SizedBox(width: ShiftSpacing.small),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              widget.camera.effectiveName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: ShiftTypography.title.toTextStyle(
                                color: palette.colors.ink,
                                platform: palette.platform,
                              ),
                            ),
                            if (subtitle.isNotEmpty)
                              Text(
                                subtitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: ShiftTypography.caption.toTextStyle(
                                  color: palette.colors.muted,
                                  platform: palette.platform,
                                ),
                              ),
                          ],
                        ),
                      ),
                      if (widget.onToggleStar != null) ...<Widget>[
                        const SizedBox(width: ShiftSpacing.small),
                        ShiftCircleButton(
                          key: const ValueKey<String>(
                            'camera_detail_star_button',
                          ),
                          icon: _isStarred
                              ? Icons.star_rounded
                              : Icons.star_border_rounded,
                          tooltip: _isStarred ? 'Unpin camera' : 'Pin camera',
                          onPressed: _toggleStar,
                        ),
                      ],
                      if (canEnterPip) ...<Widget>[
                        const SizedBox(width: ShiftSpacing.small),
                        ShiftCircleButton(
                          key: const ValueKey<String>('camera_pip_button'),
                          icon: Icons.picture_in_picture_alt_rounded,
                          tooltip: 'Picture in Picture',
                          onPressed: () => unawaited(_enterPip()),
                        ),
                      ],
                      const SizedBox(width: ShiftSpacing.small),
                      ShiftCircleButton(
                        key: const ValueKey<String>('camera_fullscreen_button'),
                        icon: Icons.fullscreen_rounded,
                        tooltip: 'Fullscreen',
                        onPressed: () => unawaited(_openFullscreen()),
                      ),
                    ],
                  ),
                ),
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: MediaQuery.sizeOf(context).height * 0.45,
                  ),
                  child: ColoredBox(
                    color: const Color(0xFF0A1114),
                    child: Center(
                      child: AspectRatio(
                        aspectRatio: 16 / 9,
                        child: _isFullscreenOpen
                            ? const ColoredBox(color: Color(0xFF0A1114))
                            : _buildVideoStage(palette, liveState),
                      ),
                    ),
                  ),
                ),
                _buildStatusRow(palette, liveState),
                if (_isRecordingMode && recState.activeWindow != null)
                  CameraPlaybackScrubber(
                    window: recState.activeWindow!,
                    position: _recordingPosition,
                    duration: _hlsPlayer?.duration,
                    markers: _recordingsController.activeWindowMarkers,
                    onSeek: (pos) => unawaited(_seekTo(pos)),
                  ),
                if (!_isRecordingMode &&
                    !liveDisabled &&
                    _effectiveSupportsPtz &&
                    _ptzPanelOpen)
                  CameraPtzPanel(controller: _ptzController),
                if (!recState.permissionDenied)
                  Expanded(
                    child: CameraRecordingsTimeline(
                      cameraId: widget.camera.id,
                      state: recState,
                      snapshotQueue: widget.snapshotQueue,
                      isLiveMode: !_isRecordingMode,
                      now: widget.now,
                      onSelectDay: _selectRecordingDay,
                      onSelectBlock: (block) =>
                          unawaited(_enterRecordedMode(block.startAt)),
                      onJumpToNextAfter: (atUtc) =>
                          unawaited(_jumpToNextAfter(atUtc)),
                      onSelectClip: (clip) => unawaited(_enterClip(clip)),
                      onSelectMode: (mode) =>
                          unawaited(_recordingsController.setClipsMode(mode)),
                      onSelectCategory: (category) => unawaited(
                        _recordingsController.setClipsCategory(category),
                      ),
                      onChangeMinConfidence: (pct) => unawaited(
                        _recordingsController.setMinConfidence(pct),
                      ),
                      onChangeClipsPage: (page) =>
                          unawaited(_recordingsController.loadClipsPage(page)),
                      onToggleMutedSource: (source) => unawaited(
                        _recordingsController.toggleMutedSource(source),
                      ),
                      onToggleMutedLabel: (label) => unawaited(
                        _recordingsController.toggleMutedLabel(label),
                      ),
                      onChangeMinSeverity: (sev) =>
                          unawaited(_recordingsController.setMinSeverity(sev)),
                      onResetVisibilityFilters: () => unawaited(
                        _recordingsController.resetVisibilityFilters(),
                      ),
                      onSemanticSearch: (query, objectClass) => unawaited(
                        _recordingsController.runSemanticSearch(
                          query,
                          objectClass: objectClass,
                        ),
                      ),
                      onClearSemanticSearch:
                          _recordingsController.clearSemanticSearch,
                      onSelectSearchHit: (hit) =>
                          unawaited(_enterSemanticHit(hit)),
                      onRetry: () => _selectRecordingDay(recState.selectedDay),
                    ),
                  )
                else
                  const Spacer(),
              ],
            ),
            if (_isRecordingMode && !recState.permissionDenied)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: CameraRecordedTransportBar(
                  isPlaying: _isRecordingPlaying,
                  onPrevious: () => unawaited(_stepPrevious()),
                  onBack10: () =>
                      unawaited(_seekRelative(const Duration(seconds: -10))),
                  onTogglePlay: () => unawaited(_togglePlayPause()),
                  onForward10: () =>
                      unawaited(_seekRelative(const Duration(seconds: 10))),
                  onNext: () => unawaited(_stepNext()),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildVideoStage(ShiftPalette palette, CameraLiveState liveState) {
    final disableAnim = MediaQuery.disableAnimationsOf(context);
    final fadeDuration = disableAnim
        ? Duration.zero
        : const Duration(milliseconds: 200);

    Widget? activeVideo;
    var showVideo = false;
    final showNativePip = _isRecordingMode && _isNativeExternalPipActive;
    final player = _hlsPlayer;
    final showInlineRecording =
        _isRecordingMode &&
        !_isNativeExternalPipActive &&
        !_isActiveRecordingFailed &&
        _pendingDartHlsPosition == null &&
        player != null &&
        player.isInitialized &&
        !player.hasError;
    final showPipIndicator = _isRecordingMode
        ? showNativePip && !_isActiveRecordingFailed
        : _pipController.isPipActive && !_pipController.isInPipWindow;
    if (showInlineRecording) {
      activeVideo = player.buildView(fit: BoxFit.contain);
      showVideo = true;
    } else if (!_isRecordingMode &&
        !_isLiveDisabledByBootstrap &&
        liveState.peer != null) {
      activeVideo = liveState.peer!.buildVideoView(fit: BoxFit.contain);
      showVideo =
          liveState.hasFirstFrame || liveState.phase == CameraLivePhase.live;
    }

    return ColoredBox(
      color: const Color(0xFF0A1114),
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          if (_posterBytes != null && !_isRecordingMode)
            Image.memory(
              _posterBytes!,
              fit: BoxFit.contain,
              gaplessPlayback: true,
              errorBuilder: (_, _, _) => const SizedBox.shrink(),
            )
          else
            const Center(
              child: Icon(
                Icons.videocam_outlined,
                color: Colors.white54,
                size: 36,
              ),
            ),
          if (activeVideo != null)
            AnimatedOpacity(
              opacity: showVideo ? 1 : 0,
              duration: fadeDuration,
              child: activeVideo,
            ),
          if (showInlineRecording && _recordingsController.state.showOverlays)
            Builder(
              builder: (_) {
                final activeOverlays = _recordingsController.activeOverlaysAt(
                  player.position,
                );
                if (activeOverlays.isEmpty) {
                  return const SizedBox.shrink();
                }
                return CameraDetectionOverlay(
                  key: const ValueKey<String>('camera_detection_overlay'),
                  detections: activeOverlays,
                  videoAspectRatio: player.aspectRatio,
                  highlightFrameId:
                      _recordingsController.state.highlightFrameId,
                );
              },
            ),
          if (showPipIndicator)
            ColoredBox(
              key: const ValueKey<String>('camera_native_pip_indicator'),
              color: Colors.black54,
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    const Icon(
                      Icons.picture_in_picture_alt_rounded,
                      color: Colors.white70,
                      size: 36,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      !_isRecordingMode || _nativeHlsPlaying
                          ? 'Playing in Picture-in-Picture'
                          : 'Paused in Picture-in-Picture',
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 13,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          if (_isRecordingMode &&
              (_isActiveRecordingFailed ||
                  (!showNativePip &&
                      _hlsPlayer != null &&
                      _hlsPlayer!.hasError &&
                      !_hlsPlayer!.isAuthError)))
            Center(
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.72),
                  borderRadius: BorderRadius.circular(ShiftRadii.small),
                ),
                child: const Text(
                  'Could not play this recording.',
                  style: TextStyle(color: Colors.white, fontSize: 13),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildStatusRow(ShiftPalette palette, CameraLiveState liveState) {
    if (_isRecordingMode) {
      final showOverlays = _recordingsController.state.showOverlays;
      final activeOverlayCount = showOverlays
          ? _recordingsController.activeOverlaysAt(_recordingPosition).length
          : 0;
      final boxesLabel = activeOverlayCount > 0
          ? 'Boxes ($activeOverlayCount)'
          : 'Boxes';
      return Padding(
        padding: const EdgeInsets.fromLTRB(
          ShiftSpacing.side,
          ShiftSpacing.small,
          ShiftSpacing.side,
          ShiftSpacing.xsmall,
        ),
        child: Row(
          children: <Widget>[
            Icon(Icons.history_rounded, size: 18, color: palette.colors.ink),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                _formatRecordedTimestamp(),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: ShiftTypography.label
                    .toTextStyle(
                      color: palette.colors.ink,
                      platform: palette.platform,
                    )
                    .copyWith(fontWeight: FontWeight.w600),
              ),
            ),
            const SizedBox(width: 6),
            Material(
              color: showOverlays ? palette.colors.ink : palette.colors.subtle,
              shape: const StadiumBorder(),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                key: const ValueKey<String>('camera_overlay_toggle_button'),
                onTap: _recordingsController.toggleOverlays,
                customBorder: const StadiumBorder(),
                child: SizedBox(
                  height: 34,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Icon(
                          showOverlays
                              ? Icons.select_all_rounded
                              : Icons.layers_clear_outlined,
                          size: 13,
                          color: showOverlays
                              ? palette.colors.surface
                              : palette.colors.ink,
                        ),
                        const SizedBox(width: 3),
                        Text(
                          boxesLabel,
                          style: ShiftTypography.caption
                              .toTextStyle(
                                color: showOverlays
                                    ? palette.colors.surface
                                    : palette.colors.ink,
                                platform: palette.platform,
                              )
                              .copyWith(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                              ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 6),
            TextButton(
              key: const ValueKey<String>('camera_back_to_live_button'),
              onPressed: _backToLive,
              style: TextButton.styleFrom(
                backgroundColor: palette.colors.subtle,
                foregroundColor: palette.colors.ink,
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                minimumSize: const Size(0, 34),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                textStyle: const TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                ),
                shape: const StadiumBorder(),
              ),
              child: const Text('Back to live'),
            ),
          ],
        ),
      );
    }

    final liveDisabled =
        _isLiveDisabledByBootstrap ||
        liveState.phase == CameraLivePhase.liveOff;
    final label = liveDisabled ? 'Live off' : liveState.statusLabel;
    final audioAvailable = !liveDisabled && liveState.hasAudioTrack;
    final detail = liveDisabled
        ? _isLiveDisabledByBootstrap
              ? _liveDisabledReason
              : (liveState.detailMessage ?? liveOffMessage)
        : liveState.detailMessage ?? liveState.resolutionLabel;
    final dotColor = switch (liveDisabled
        ? CameraLivePhase.liveOff
        : liveState.phase) {
      CameraLivePhase.live => palette.status.critical.fill,
      CameraLivePhase.connecting ||
      CameraLivePhase.reconnecting => palette.status.warning.fill,
      _ => palette.colors.outline,
    };

    return Padding(
      padding: const EdgeInsets.fromLTRB(
        ShiftSpacing.side,
        ShiftSpacing.small,
        ShiftSpacing.side,
        ShiftSpacing.xsmall,
      ),
      child: Row(
        children: <Widget>[
          Container(
            width: 10,
            height: 10,
            decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  label,
                  style: ShiftTypography.label
                      .toTextStyle(
                        color: palette.colors.ink,
                        platform: palette.platform,
                      )
                      .copyWith(fontWeight: FontWeight.w700),
                ),
                if (detail != null && detail.isNotEmpty)
                  Text(
                    detail,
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
          if (!liveDisabled &&
              liveState.phase == CameraLivePhase.ended &&
              liveState.canRetry) ...<Widget>[
            const SizedBox(width: ShiftSpacing.xsmall),
            TextButton(
              onPressed: () => unawaited(_liveController.retry()),
              style: TextButton.styleFrom(
                backgroundColor: palette.colors.subtle,
                foregroundColor: palette.colors.ink,
                minimumSize: Size(0, palette.minTapTarget),
                shape: const StadiumBorder(),
              ),
              child: const Text('Try again'),
            ),
          ],
          if (!liveDisabled &&
              widget.camera.streamProfiles.isNotEmpty) ...<Widget>[
            const SizedBox(width: ShiftSpacing.xsmall),
            CameraQualityPill(
              key: const ValueKey<String>('camera_quality_button'),
              label: _qualityLabel,
              onPressed: () => showCameraQualitySheet(
                context,
                profiles: widget.camera.streamProfiles,
                selectedProfileId: _selectedStreamProfileId,
                onSelect: (id) => unawaited(_selectStreamProfile(id)),
              ),
            ),
          ],
          if (!liveDisabled && _effectiveSupportsPtz) ...<Widget>[
            const SizedBox(width: ShiftSpacing.xsmall),
            Tooltip(
              message: _ptzPanelOpen ? 'Hide PTZ controls' : 'PTZ controls',
              child: Semantics(
                button: true,
                label: 'PTZ controls',
                child: Material(
                  color: _ptzPanelOpen
                      ? palette.colors.ink
                      : palette.colors.subtle,
                  shape: const StadiumBorder(),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    key: const ValueKey<String>('camera_ptz_toggle_button'),
                    onTap: _togglePtzPanel,
                    customBorder: const StadiumBorder(),
                    child: SizedBox(
                      height: 36,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Icon(
                              Icons.control_camera_rounded,
                              size: 16,
                              color: _ptzPanelOpen
                                  ? palette.colors.surface
                                  : palette.colors.ink,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              'PTZ',
                              style: ShiftTypography.caption
                                  .toTextStyle(
                                    color: _ptzPanelOpen
                                        ? palette.colors.surface
                                        : palette.colors.ink,
                                    platform: palette.platform,
                                  )
                                  .copyWith(fontWeight: FontWeight.w600),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
          const SizedBox(width: ShiftSpacing.xsmall),
          ShiftCircleButton(
            key: const ValueKey<String>('camera_audio_toggle_button'),
            icon: audioAvailable && !_liveController.audioMuted
                ? Icons.volume_up_rounded
                : Icons.volume_off_rounded,
            tooltip: !audioAvailable
                ? 'No audio'
                : _liveController.audioMuted
                ? 'Unmute audio'
                : 'Mute audio',
            size: 36,
            onPressed: audioAvailable
                ? () => unawaited(
                    _liveController.setAudioMuted(!_liveController.audioMuted),
                  )
                : null,
          ),
        ],
      ),
    );
  }
}

class _DetailUiNotifier extends ChangeNotifier {
  void ping() => notifyListeners();
}

/// Loads a [CameraSource] by ID when `/cameras/:id` is opened without `extra`.
class CameraDetailRouteLoader extends StatefulWidget {
  const CameraDetailRouteLoader({
    super.key,
    required this.cameraId,
    required this.api,
    required this.snapshotQueue,
    required this.baseUri,
    this.bootstrap,
    this.liveRegistry,
    this.peerFactory,
    this.hlsPlayerFactory,
    required this.pipController,
    this.isStarred = false,
    this.onToggleStar,
    this.initialSearchHit,
    this.isAppLocked,
    this.waitUntilUnlocked,
  });

  final String cameraId;
  final CameraApi api;
  final CameraSnapshotQueue snapshotQueue;
  final Uri baseUri;
  final BootstrapInfo? bootstrap;
  final CameraLiveSessionRegistry? liveRegistry;
  final CameraWebRtcPeerFactory? peerFactory;
  final CameraHlsPlayerFactory? hlsPlayerFactory;
  final CameraPipController pipController;
  final bool isStarred;
  final ValueChanged<bool>? onToggleStar;
  final CameraSemanticSearchHit? initialSearchHit;
  final bool Function()? isAppLocked;
  final Future<void> Function()? waitUntilUnlocked;

  @override
  State<CameraDetailRouteLoader> createState() =>
      _CameraDetailRouteLoaderState();
}

class _CameraDetailRouteLoaderState extends State<CameraDetailRouteLoader> {
  Future<CameraSource?>? _future;

  @override
  void initState() {
    super.initState();
    _future = _resolve();
  }

  Future<CameraSource?> _resolve() async {
    final query = 'in:camera_sources id:${srqlQuote(widget.cameraId)} limit:1';
    final result = await widget.api.auth.run(
      (token) => widget.api.api.runSrqlQuery(
        baseUri: widget.baseUri,
        accessToken: token,
        query: query,
        limit: 1,
      ),
    );
    if (result.results.isEmpty) return null;
    final cam = CameraSource.fromJson(result.results.first);
    return cam.id.isEmpty ? null : cam;
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return FutureBuilder<CameraSource?>(
      future: _future,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return Scaffold(
            backgroundColor: palette.colors.canvas,
            body: SafeArea(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.all(ShiftSpacing.side),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: ShiftCircleButton(
                        icon: Icons.chevron_left_rounded,
                        tooltip: 'Back',
                        onPressed: () => Navigator.of(context).maybePop(),
                      ),
                    ),
                  ),
                  AspectRatio(
                    aspectRatio: 16 / 9,
                    child: ShiftSkeleton.block(height: 220, borderRadius: 0),
                  ),
                ],
              ),
            ),
          );
        }
        final camera = snapshot.data;
        if (snapshot.hasError || camera == null) {
          return Scaffold(
            backgroundColor: palette.colors.canvas,
            body: SafeArea(
              child: Column(
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.all(ShiftSpacing.side),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: ShiftCircleButton(
                        icon: Icons.chevron_left_rounded,
                        tooltip: 'Back',
                        onPressed: () => Navigator.of(context).maybePop(),
                      ),
                    ),
                  ),
                  Expanded(
                    child: ShiftErrorView(
                      title: 'Camera not found',
                      message: snapshot.hasError
                          ? 'Could not load this camera right now.'
                          : 'This camera could not be found on this server.',
                      onRetry: () => setState(() => _future = _resolve()),
                    ),
                  ),
                ],
              ),
            ),
          );
        }
        return CameraDetailScreen(
          camera: camera,
          api: widget.api,
          snapshotQueue: widget.snapshotQueue,
          baseUri: widget.baseUri,
          bootstrap: widget.bootstrap,
          liveRegistry: widget.liveRegistry,
          peerFactory: widget.peerFactory,
          hlsPlayerFactory: widget.hlsPlayerFactory,
          pipController: widget.pipController,
          isStarred: widget.isStarred,
          onToggleStar: widget.onToggleStar,
          initialSearchHit: widget.initialSearchHit,
          isAppLocked: widget.isAppLocked,
          waitUntilUnlocked: widget.waitUntilUnlocked,
        );
      },
    );
  }
}
