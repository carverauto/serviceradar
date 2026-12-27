import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../theme/shift_theme.dart';
import 'camera_controls.dart';
import 'camera_models.dart';
import 'camera_playback_scrubber.dart';
import 'camera_ptz_controller.dart';

/// Full-bleed immersive camera viewer pushed via [Navigator] so the active
/// WebRTC live stream or HLS recording stays mounted without reconnecting.
class CameraFullscreenPage extends StatefulWidget {
  const CameraFullscreenPage({
    super.key,
    required this.camera,
    required this.listenable,
    required this.ptzController,
    required this.buildVideoStage,
    required this.isRecordingMode,
    required this.statusBadgeLabel,
    required this.isLiveActive,
    required this.qualityLabel,
    required this.selectedProfileId,
    required this.onSelectProfile,
    required this.isPlayingRecording,
    required this.onPreviousBlock,
    required this.onBack10,
    required this.onTogglePlay,
    required this.onForward10,
    required this.onNextBlock,
    required this.onBackToLive,
    this.showOverlays,
    this.onToggleOverlays,
    this.activeWindow,
    this.playbackPosition,
    this.playbackDuration,
    this.activeWindowMarkers,
    this.onSeek,
    this.initialPtzVisible = false,
    this.canEnterPip,
    this.onEnterPip,
    this.isInPipWindow,
  });

  final CameraSource camera;
  final Listenable listenable;
  final CameraPtzController ptzController;
  final Widget Function(BuildContext context) buildVideoStage;
  final bool Function() isRecordingMode;
  final String Function() statusBadgeLabel;
  final bool Function() isLiveActive;
  final String Function() qualityLabel;
  final String? Function() selectedProfileId;
  final ValueChanged<String?> onSelectProfile;
  final bool Function() isPlayingRecording;
  final VoidCallback onPreviousBlock;
  final VoidCallback onBack10;
  final VoidCallback onTogglePlay;
  final VoidCallback onForward10;
  final VoidCallback onNextBlock;
  final VoidCallback onBackToLive;
  final bool Function()? showOverlays;
  final VoidCallback? onToggleOverlays;
  final CameraPlaybackWindow? Function()? activeWindow;
  final Duration Function()? playbackPosition;
  final Duration? Function()? playbackDuration;
  final List<CameraEventMarker> Function()? activeWindowMarkers;
  final ValueChanged<Duration>? onSeek;
  final bool initialPtzVisible;
  final bool Function()? canEnterPip;
  final VoidCallback? onEnterPip;
  final bool Function()? isInPipWindow;

  @override
  State<CameraFullscreenPage> createState() => _CameraFullscreenPageState();
}

class _CameraFullscreenPageState extends State<CameraFullscreenPage> {
  bool _showHud = true;
  late bool _showPtz;

  bool get _supportsPtzMovement {
    final caps = widget.camera.ptzCapabilities;
    if (caps != null) return caps.panTilt || caps.zoom;
    if (!widget.ptzController.isSupported) return false;
    final probed = widget.ptzController.capabilities;
    return probed.panTilt || probed.zoom || !probed.isSupported;
  }

  @override
  void initState() {
    super.initState();
    _showPtz = _supportsPtzMovement && widget.initialPtzVisible;
    unawaited(
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky),
    );
    unawaited(
      SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
        DeviceOrientation.portraitUp,
      ]),
    );
  }

  @override
  void dispose() {
    unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    unawaited(SystemChrome.setPreferredOrientations(const []));
    super.dispose();
  }

  void _toggleHud() {
    setState(() => _showHud = !_showHud);
  }

  void _togglePtz() {
    final next = !_showPtz;
    setState(() => _showPtz = next);
    if (next) {
      unawaited(widget.ptzController.prepare());
    } else {
      unawaited(widget.ptzController.stopMove());
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Scaffold(
      backgroundColor: Colors.black,
      body: ListenableBuilder(
        listenable: widget.listenable,
        builder: (context, _) {
          final recordingMode = widget.isRecordingMode();
          final badge = widget.statusBadgeLabel();
          final liveActive = widget.isLiveActive();
          final hasProfiles = widget.camera.streamProfiles.isNotEmpty;
          final supportsPtz = _supportsPtzMovement;
          final inPipWindow = widget.isInPipWindow?.call() ?? false;
          final showPipButton =
              (widget.canEnterPip?.call() ?? false) &&
              widget.onEnterPip != null;
          if (inPipWindow) {
            return Center(
              child: AspectRatio(
                aspectRatio: 16 / 9,
                child: widget.buildVideoStage(context),
              ),
            );
          }

          return Stack(
            fit: StackFit.expand,
            children: <Widget>[
              GestureDetector(
                behavior: HitTestBehavior.translucent,
                onTap: _toggleHud,
                child: InteractiveViewer(
                  key: const ValueKey<String>('camera_fullscreen_zoom'),
                  minScale: 1.0,
                  maxScale: 4.0,
                  child: Center(
                    child: AspectRatio(
                      aspectRatio: 16 / 9,
                      child: widget.buildVideoStage(context),
                    ),
                  ),
                ),
              ),
              if (_showHud)
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: Container(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: <Color>[
                          Colors.black.withValues(alpha: 0.72),
                          Colors.black.withValues(alpha: 0),
                        ],
                      ),
                    ),
                    child: SafeArea(
                      bottom: false,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(12, 8, 12, 18),
                        child: Row(
                          children: <Widget>[
                            _HudCircleButton(
                              key: const ValueKey<String>(
                                'camera_exit_fullscreen_button',
                              ),
                              icon: Icons.fullscreen_exit_rounded,
                              tooltip: 'Exit fullscreen',
                              onPressed: () => Navigator.of(context).maybePop(),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: <Widget>[
                                  Text(
                                    widget.camera.effectiveName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 16,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: <Widget>[
                                      Container(
                                        width: 8,
                                        height: 8,
                                        decoration: BoxDecoration(
                                          color: recordingMode
                                              ? Colors.white70
                                              : liveActive
                                              ? palette.status.critical.fill
                                              : palette.status.warning.fill,
                                          shape: BoxShape.circle,
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      Flexible(
                                        child: Text(
                                          badge,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            color: Colors.white70,
                                            fontSize: 12,
                                            fontWeight: FontWeight.w500,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                            if (!recordingMode && hasProfiles) ...<Widget>[
                              const SizedBox(width: 8),
                              CameraQualityPill(
                                key: const ValueKey<String>(
                                  'camera_fullscreen_quality_pill',
                                ),
                                label: widget.qualityLabel(),
                                onDarkOverlay: true,
                                onPressed: () => showCameraQualitySheet(
                                  context,
                                  profiles: widget.camera.streamProfiles,
                                  selectedProfileId: widget.selectedProfileId(),
                                  onSelect: widget.onSelectProfile,
                                ),
                              ),
                            ],
                            if (showPipButton) ...<Widget>[
                              const SizedBox(width: 8),
                              _HudCircleButton(
                                key: const ValueKey<String>(
                                  'camera_fullscreen_pip_button',
                                ),
                                icon: Icons.picture_in_picture_alt_rounded,
                                tooltip: 'Picture in Picture',
                                onPressed: widget.onEnterPip!,
                              ),
                            ],
                            if (!recordingMode && supportsPtz) ...<Widget>[
                              const SizedBox(width: 8),
                              _HudCircleButton(
                                key: const ValueKey<String>(
                                  'camera_fullscreen_ptz_toggle',
                                ),
                                icon: Icons.control_camera_rounded,
                                tooltip: _showPtz
                                    ? 'Hide PTZ controls'
                                    : 'Show PTZ controls',
                                active: _showPtz,
                                onPressed: _togglePtz,
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              if (_showHud && !recordingMode && supportsPtz && _showPtz)
                Positioned(
                  right: 16,
                  bottom: 16,
                  child: SafeArea(
                    top: false,
                    left: false,
                    child: CameraPtzOverlayPad(
                      controller: widget.ptzController,
                    ),
                  ),
                ),
              if (_showHud && recordingMode)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: <Widget>[
                            if (widget.onToggleOverlays != null) ...<Widget>[
                              TextButton.icon(
                                key: const ValueKey<String>(
                                  'camera_fullscreen_overlay_toggle',
                                ),
                                onPressed: widget.onToggleOverlays,
                                icon: Icon(
                                  (widget.showOverlays?.call() ?? true)
                                      ? Icons.select_all_rounded
                                      : Icons.layers_clear_outlined,
                                  size: 16,
                                ),
                                label: const Text('Boxes'),
                                style: TextButton.styleFrom(
                                  backgroundColor:
                                      (widget.showOverlays?.call() ?? true)
                                      ? Colors.white.withValues(alpha: 0.92)
                                      : Colors.black.withValues(alpha: 0.68),
                                  foregroundColor:
                                      (widget.showOverlays?.call() ?? true)
                                      ? Colors.black
                                      : Colors.white,
                                  side: const BorderSide(
                                    color: Colors.white24,
                                    width: 0.75,
                                  ),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                    vertical: 10,
                                  ),
                                  shape: const StadiumBorder(),
                                ),
                              ),
                              const SizedBox(width: 8),
                            ],
                            TextButton(
                              key: const ValueKey<String>(
                                'camera_fullscreen_back_to_live',
                              ),
                              onPressed: widget.onBackToLive,
                              style: TextButton.styleFrom(
                                backgroundColor: Colors.black.withValues(
                                  alpha: 0.68,
                                ),
                                foregroundColor: Colors.white,
                                side: const BorderSide(
                                  color: Colors.white24,
                                  width: 0.75,
                                ),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 16,
                                  vertical: 10,
                                ),
                                shape: const StadiumBorder(),
                              ),
                              child: const Text('Back to live'),
                            ),
                          ],
                        ),
                      ),
                      if (widget.activeWindow?.call() != null &&
                          widget.onSeek != null)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                          child: CameraPlaybackScrubber(
                            window: widget.activeWindow!.call()!,
                            position:
                                widget.playbackPosition?.call() ??
                                Duration.zero,
                            duration: widget.playbackDuration?.call(),
                            markers:
                                widget.activeWindowMarkers?.call() ?? const [],
                            onSeek: widget.onSeek!,
                            onDarkOverlay: true,
                          ),
                        ),
                      CameraRecordedTransportBar(
                        isPlaying: widget.isPlayingRecording(),
                        onPrevious: widget.onPreviousBlock,
                        onBack10: widget.onBack10,
                        onTogglePlay: widget.onTogglePlay,
                        onForward10: widget.onForward10,
                        onNext: widget.onNextBlock,
                        onDarkOverlay: true,
                      ),
                    ],
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

class _HudCircleButton extends StatelessWidget {
  const _HudCircleButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.active = false,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final bg = active ? Colors.white : Colors.black.withValues(alpha: 0.56);
    final fg = active ? Colors.black : Colors.white;
    return Tooltip(
      message: tooltip,
      child: Semantics(
        button: true,
        label: tooltip,
        child: Material(
          color: bg,
          shape: CircleBorder(
            side: BorderSide(
              color: active ? Colors.white : Colors.white24,
              width: 0.75,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onPressed,
            customBorder: const CircleBorder(),
            child: SizedBox(
              width: 44,
              height: 44,
              child: Icon(icon, size: 20, color: fg),
            ),
          ),
        ),
      ),
    );
  }
}
