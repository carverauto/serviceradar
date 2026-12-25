import 'dart:async';
import 'dart:typed_data';
import 'dart:ui';

import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/bootstrap.dart';
import '../../core/queries/query_builder.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/shift_chrome.dart';
import '../../widgets/shift_states.dart';
import 'camera_api.dart';
import 'camera_hls_player.dart';
import 'camera_live_controller.dart';
import 'camera_models.dart';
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
    this.isMetered = false,
    this.now,
  });

  final CameraSource camera;
  final CameraApi api;
  final CameraSnapshotQueue snapshotQueue;
  final Uri baseUri;
  final BootstrapInfo? bootstrap;
  final CameraLiveSessionRegistry? liveRegistry;
  final CameraWebRtcPeerFactory? peerFactory;
  final CameraHlsPlayerFactory? hlsPlayerFactory;
  final bool isMetered;
  final DateTime? now;

  @override
  State<CameraDetailScreen> createState() => _CameraDetailScreenState();
}

class _CameraDetailScreenState extends State<CameraDetailScreen>
    with WidgetsBindingObserver {
  late final CameraLiveController _liveController;
  late final CameraRecordingsController _recordingsController;
  late final CameraHlsPlayerFactory _hlsFactory;

  CameraHlsPlayer? _hlsPlayer;
  Uri? _activePlaylistUri;
  bool _isRecordingMode = false;
  bool _isFullscreen = false;
  bool _renewingTicket = false;
  bool _pausedByLifecycle = false;
  Uint8List? _posterBytes;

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

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _hlsFactory = widget.hlsPlayerFactory ?? const VideoPlayerHlsFactory();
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
      initialDay: widget.now,
    )..addListener(_onControllersChanged);

    _loadPoster();
    unawaited(
      _recordingsController.loadDay(
        widget.now ?? DateTime.now(),
        streamProfileId: widget.camera.primaryProfileId,
      ),
    );
    if (!_isLiveDisabledByBootstrap) {
      unawaited(_startLive());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _disposeHlsPlayer();
    _liveController
      ..removeListener(_onControllersChanged)
      ..dispose();
    _recordingsController
      ..removeListener(_onControllersChanged)
      ..dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _pausedByLifecycle = true;
      unawaited(_liveController.onBackground(pipActive: false));
      final player = _hlsPlayer;
      if (player != null && player.isPlaying) {
        unawaited(player.pause());
      }
    } else if (state == AppLifecycleState.resumed && _pausedByLifecycle) {
      _pausedByLifecycle = false;
      if (!_isRecordingMode && !_isLiveDisabledByBootstrap) {
        unawaited(_startLive());
      }
    }
  }

  void _onControllersChanged() {
    if (!mounted) return;
    final uri = _recordingsController.state.playlistUri;
    if (_isRecordingMode && uri != null && uri != _activePlaylistUri) {
      unawaited(_attachHlsPlayer(uri));
    }
    setState(() {});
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
        setState(() => _posterBytes = res.bytes);
      }
    });
  }

  Future<void> _startLive() async {
    await _liveController.start(
      tileWidth: 1280,
      tileHeight: 720,
      isMetered: widget.isMetered,
      fallbackProfileId: widget.camera.primaryProfileId,
    );
  }

  Future<void> _enterRecordedMode(DateTime targetUtc) async {
    setState(() => _isRecordingMode = true);
    await _liveController.stop(reason: 'switched_to_recording');
    final window = await _recordingsController.playFrom(
      targetUtc,
      streamProfileId: widget.camera.primaryProfileId,
    );
    if (!mounted || window == null) return;
    final uri = _recordingsController.state.playlistUri;
    if (uri != null && uri != _activePlaylistUri) {
      await _attachHlsPlayer(uri);
    }
  }

  Future<void> _backToLive() async {
    _disposeHlsPlayer();
    setState(() {
      _isRecordingMode = false;
      _activePlaylistUri = null;
    });
    if (!_isLiveDisabledByBootstrap) {
      await _startLive();
    }
  }

  Future<void> _attachHlsPlayer(Uri playlistUri) async {
    _disposeHlsPlayer();
    _activePlaylistUri = playlistUri;
    final player = _hlsFactory.create(playlistUri);
    _hlsPlayer = player;
    player.onStateChanged = () => _handleHlsStateChanged(player);
    try {
      await player.initialize();
      if (!mounted || _hlsPlayer != player) return;
      await player.play();
      if (mounted) setState(() {});
    } on Object {
      if (!mounted || _hlsPlayer != player) return;
      if (player.isAuthError) {
        unawaited(_renewExpiredTicket());
      } else {
        setState(() {});
      }
    }
  }

  void _handleHlsStateChanged(CameraHlsPlayer player) {
    if (!mounted || _hlsPlayer != player) return;
    if (player.hasError && player.isAuthError) {
      unawaited(_renewExpiredTicket());
      return;
    }
    if (player.isInitialized) {
      unawaited(
        _recordingsController.prefetchNextWindowIfNeeded(player.position),
      );
    }
    setState(() {});
  }

  Future<void> _renewExpiredTicket() async {
    if (_renewingTicket || !_isRecordingMode) return;
    final active = _recordingsController.state.activeWindow;
    if (active == null) return;
    _renewingTicket = true;
    try {
      final resumeUs =
          active.fromUs + (_hlsPlayer?.position.inMicroseconds ?? 0);
      final resumeUtc = DateTime.fromMicrosecondsSinceEpoch(
        resumeUs,
        isUtc: true,
      );
      await _recordingsController.renewExpiredTicket(resumeUtc);
    } finally {
      _renewingTicket = false;
    }
  }

  void _disposeHlsPlayer() {
    final player = _hlsPlayer;
    _hlsPlayer = null;
    _activePlaylistUri = null;
    if (player != null) {
      player.onStateChanged = null;
      unawaited(player.dispose());
    }
  }

  Future<void> _togglePlayPause() async {
    final player = _hlsPlayer;
    if (player == null) return;
    if (player.isPlaying) {
      await player.pause();
    } else {
      await player.play();
    }
    if (mounted) setState(() {});
  }

  Future<void> _seekRelative(Duration delta) async {
    final player = _hlsPlayer;
    if (player == null) return;
    await player.seekTo(player.position + delta);
    if (mounted) setState(() {});
  }

  Future<void> _stepPrevious() async {
    final window = await _recordingsController.stepPreviousBlock();
    if (!mounted || window == null) return;
    setState(() => _isRecordingMode = true);
    await _liveController.stop(reason: 'switched_to_recording');
  }

  Future<void> _stepNext() async {
    final window = await _recordingsController.stepNextBlock();
    if (!mounted || window == null) return;
    setState(() => _isRecordingMode = true);
    await _liveController.stop(reason: 'switched_to_recording');
  }

  String _formatRecordedTimestamp() {
    final active = _recordingsController.state.activeWindow;
    if (active == null) return 'Recorded clip';
    final posUs = _hlsPlayer?.position.inMicroseconds ?? 0;
    final current = DateTime.fromMicrosecondsSinceEpoch(
      active.fromUs + posUs,
      isUtc: true,
    ).toLocal();
    final todayBase = (widget.now ?? DateTime.now()).toLocal();
    final today = DateTime(todayBase.year, todayBase.month, todayBase.day);
    final day = DateTime(current.year, current.month, current.day);
    final diff = today.difference(day).inDays;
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
    final subtitle = [
      if (widget.camera.site?.trim().isNotEmpty == true)
        widget.camera.site!.trim(),
      if (widget.camera.vendor?.trim().isNotEmpty == true)
        widget.camera.vendor!.trim(),
    ].join(' · ');

    if (_isFullscreen) {
      return Scaffold(
        backgroundColor: Colors.black,
        body: SafeArea(
          child: Stack(
            fit: StackFit.expand,
            children: <Widget>[
              Center(
                child: AspectRatio(
                  aspectRatio: 16 / 9,
                  child: _buildVideoStage(palette, liveState),
                ),
              ),
              Positioned(
                top: ShiftSpacing.small,
                right: ShiftSpacing.side,
                child: ShiftCircleButton(
                  icon: Icons.fullscreen_exit_rounded,
                  tooltip: 'Exit fullscreen',
                  onPressed: () => setState(() => _isFullscreen = false),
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
                      const SizedBox(width: ShiftSpacing.small),
                      ShiftCircleButton(
                        key: const ValueKey<String>('camera_fullscreen_button'),
                        icon: Icons.fullscreen_rounded,
                        tooltip: 'Fullscreen',
                        onPressed: () => setState(() => _isFullscreen = true),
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
                        child: _buildVideoStage(palette, liveState),
                      ),
                    ),
                  ),
                ),
                _buildStatusRow(palette, liveState),
                if (!recState.permissionDenied)
                  Expanded(
                    child: CameraRecordingsTimeline(
                      cameraId: widget.camera.id,
                      state: recState,
                      snapshotQueue: widget.snapshotQueue,
                      isLiveMode: !_isRecordingMode,
                      now: widget.now,
                      onSelectDay: (day) => unawaited(
                        _recordingsController.loadDay(
                          day,
                          streamProfileId: widget.camera.primaryProfileId,
                        ),
                      ),
                      onSelectBlock: (block) =>
                          unawaited(_enterRecordedMode(block.startAt)),
                      onJumpToNextAfter: (atUtc) async {
                        await _liveController.stop(
                          reason: 'switched_to_recording',
                        );
                        if (!mounted) return;
                        setState(() => _isRecordingMode = true);
                        await _recordingsController.jumpToNextRecordedAfter(
                          atUtc,
                        );
                      },
                      onRetry: () => unawaited(
                        _recordingsController.loadDay(
                          recState.selectedDay,
                          streamProfileId: widget.camera.primaryProfileId,
                        ),
                      ),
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
                child: _RecordedTransportBar(
                  isPlaying: _hlsPlayer?.isPlaying ?? false,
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
    if (_isRecordingMode) {
      final player = _hlsPlayer;
      if (player != null && player.isInitialized) {
        activeVideo = player.buildView(fit: BoxFit.contain);
        showVideo = true;
      }
    } else if (!_isLiveDisabledByBootstrap && liveState.peer != null) {
      activeVideo = liveState.peer!.buildVideoView(fit: BoxFit.contain);
      showVideo =
          liveState.hasFirstFrame || liveState.phase == CameraLivePhase.live;
    }

    return ColoredBox(
      color: const Color(0xFF0A1114),
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          if (_posterBytes != null)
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
          if (_isRecordingMode &&
              _hlsPlayer != null &&
              _hlsPlayer!.hasError &&
              !_hlsPlayer!.isAuthError)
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
            const SizedBox(width: 8),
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
            const SizedBox(width: ShiftSpacing.small),
            TextButton(
              key: const ValueKey<String>('camera_back_to_live_button'),
              onPressed: _backToLive,
              style: TextButton.styleFrom(
                backgroundColor: palette.colors.subtle,
                foregroundColor: palette.colors.ink,
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 10,
                ),
                minimumSize: Size(0, palette.minTapTarget),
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
            const SizedBox(width: ShiftSpacing.small),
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
          const SizedBox(width: ShiftSpacing.small),
          const ShiftCircleButton(
            icon: Icons.volume_off_rounded,
            tooltip: 'Audio is muted',
            onPressed: null,
          ),
        ],
      ),
    );
  }
}

class _RecordedTransportBar extends StatelessWidget {
  const _RecordedTransportBar({
    required this.isPlaying,
    required this.onPrevious,
    required this.onBack10,
    required this.onTogglePlay,
    required this.onForward10,
    required this.onNext,
  });

  final bool isPlaying;
  final VoidCallback onPrevious;
  final VoidCallback onBack10;
  final VoidCallback onTogglePlay;
  final VoidCallback onForward10;
  final VoidCallback onNext;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final isLight = palette.brightness == Brightness.light;
    final bg = isLight
        ? palette.colors.surface.withValues(alpha: 0.94)
        : palette.colors.raised.withValues(alpha: 0.94);

    return SafeArea(
      top: false,
      minimum: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(999),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: palette.colors.line, width: 0.75),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: <Widget>[
                ShiftCircleButton(
                  key: const ValueKey<String>('camera_prev_block_button'),
                  icon: Icons.skip_previous_rounded,
                  tooltip: 'Previous recording',
                  onPressed: onPrevious,
                ),
                ShiftCircleButton(
                  key: const ValueKey<String>('camera_back_10_button'),
                  icon: Icons.replay_10_rounded,
                  tooltip: 'Back 10 seconds',
                  onPressed: onBack10,
                ),
                Semantics(
                  button: true,
                  label: isPlaying ? 'Pause' : 'Play',
                  child: Material(
                    color: palette.colors.ink,
                    shape: const StadiumBorder(),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      key: const ValueKey<String>('camera_play_pause_button'),
                      onTap: onTogglePlay,
                      child: SizedBox(
                        width: 78,
                        height: 50,
                        child: Icon(
                          isPlaying
                              ? Icons.pause_rounded
                              : Icons.play_arrow_rounded,
                          color: palette.colors.surface,
                          size: 28,
                        ),
                      ),
                    ),
                  ),
                ),
                ShiftCircleButton(
                  key: const ValueKey<String>('camera_forward_10_button'),
                  icon: Icons.forward_10_rounded,
                  tooltip: 'Forward 10 seconds',
                  onPressed: onForward10,
                ),
                ShiftCircleButton(
                  key: const ValueKey<String>('camera_next_block_button'),
                  icon: Icons.skip_next_rounded,
                  tooltip: 'Next recording',
                  onPressed: onNext,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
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
  });

  final String cameraId;
  final CameraApi api;
  final CameraSnapshotQueue snapshotQueue;
  final Uri baseUri;
  final BootstrapInfo? bootstrap;
  final CameraLiveSessionRegistry? liveRegistry;
  final CameraWebRtcPeerFactory? peerFactory;
  final CameraHlsPlayerFactory? hlsPlayerFactory;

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
    try {
      final result = await widget.api.auth.run(
        (token) => widget.api.api.runSrqlQuery(
          baseUri: widget.baseUri,
          accessToken: token,
          query: query,
          limit: 1,
        ),
      );
      if (result.results.isNotEmpty) {
        final cam = CameraSource.fromJson(result.results.first);
        if (cam.id.isNotEmpty) return cam;
      }
    } on Object {
      // Fallback to bounded list scan below.
    }

    final page = await widget.api.listCameras(limit: 200);
    for (final cam in page.cameras) {
      if (cam.id == widget.cameraId) return cam;
    }
    return null;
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
        );
      },
    );
  }
}
