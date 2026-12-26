import 'package:material_ui/material_ui.dart';
import 'package:video_player/video_player.dart';

/// Abstract HLS player interface so widget tests can exercise recorded
/// playback without native `video_player` platform channels.
abstract interface class CameraHlsPlayer {
  Future<void> initialize();
  Future<void> play();
  Future<void> pause();
  Future<void> seekTo(Duration position);

  Duration get position;
  Duration get duration;
  double? get aspectRatio;
  bool get isPlaying;
  bool get isInitialized;
  bool get hasError;
  bool get isAuthError;
  String? get errorDescription;

  VoidCallback? onStateChanged;

  Widget buildView({BoxFit fit = BoxFit.contain});

  Future<void> dispose();
}

/// Factory creating [CameraHlsPlayer] instances for ticketed HLS playlists.
abstract interface class CameraHlsPlayerFactory {
  CameraHlsPlayer create(Uri playlistUri);
}

/// Production [CameraHlsPlayerFactory] backed by `package:video_player`.
class VideoPlayerHlsFactory implements CameraHlsPlayerFactory {
  const VideoPlayerHlsFactory();

  @override
  CameraHlsPlayer create(Uri playlistUri) => VideoPlayerHlsAdapter(playlistUri);
}

/// Default HLS playback adapter wrapping [VideoPlayerController.networkUrl].
///
/// Audio is always muted (`setVolume(0.0)`) per the mobile camera contract.
/// Sensitive playlist paths and media tokens are never surfaced in error
/// messages or logs. Background playback is allowed so the owning screen,
/// not `video_player`, decides when app lifecycle pauses playback (Android
/// Picture-in-Picture keeps this player rendering while the Activity is
/// paused).
class VideoPlayerHlsAdapter implements CameraHlsPlayer {
  VideoPlayerHlsAdapter(Uri playlistUri)
    : _controller = VideoPlayerController.networkUrl(
        playlistUri,
        formatHint: VideoFormat.hls,
        videoPlayerOptions: VideoPlayerOptions(
          mixWithOthers: true,
          allowBackgroundPlayback: true,
        ),
      );

  final VideoPlayerController _controller;
  bool _disposed = false;
  bool _listenerAttached = false;

  @override
  VoidCallback? onStateChanged;

  void _handleValueChanged() {
    if (_disposed) return;
    onStateChanged?.call();
  }

  @override
  Future<void> initialize() async {
    if (_disposed) return;
    if (!_listenerAttached) {
      _controller.addListener(_handleValueChanged);
      _listenerAttached = true;
    }
    await _controller.initialize();
    if (_disposed) return;
    await _controller.setVolume(0.0);
  }

  @override
  Future<void> play() async {
    if (_disposed) return;
    await _controller.setVolume(0.0);
    await _controller.play();
  }

  @override
  Future<void> pause() async {
    if (_disposed) return;
    await _controller.pause();
  }

  @override
  Future<void> seekTo(Duration position) async {
    if (_disposed) return;
    final clamped = position < Duration.zero
        ? Duration.zero
        : (duration > Duration.zero && position > duration)
        ? duration
        : position;
    await _controller.seekTo(clamped);
  }

  @override
  Duration get position => _controller.value.position;

  @override
  Duration get duration => _controller.value.duration;

  @override
  double? get aspectRatio {
    if (!_controller.value.isInitialized) return null;
    final size = _controller.value.size;
    if (size.width <= 0 || size.height <= 0) return null;
    return size.width / size.height;
  }

  @override
  bool get isPlaying => _controller.value.isPlaying;

  @override
  bool get isInitialized => _controller.value.isInitialized;

  @override
  bool get hasError => _controller.value.hasError;

  @override
  bool get isAuthError {
    final raw = _controller.value.errorDescription?.toLowerCase() ?? '';
    return raw.contains('403') ||
        raw.contains('401') ||
        raw.contains('forbidden') ||
        raw.contains('unauthorized') ||
        raw.contains('expired');
  }

  @override
  String? get errorDescription {
    if (!_controller.value.hasError) return null;
    // Never forward raw platform error text that could contain the signed URL.
    return isAuthError
        ? 'Playback access expired.'
        : 'Could not play this recording.';
  }

  @override
  Widget buildView({BoxFit fit = BoxFit.contain}) {
    if (!_controller.value.isInitialized) {
      return const SizedBox.shrink();
    }
    final size = _controller.value.size;
    if (size.width <= 0 || size.height <= 0) {
      return VideoPlayer(_controller);
    }
    return FittedBox(
      fit: fit,
      clipBehavior: Clip.hardEdge,
      child: SizedBox(
        width: size.width,
        height: size.height,
        child: VideoPlayer(_controller),
      ),
    );
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    onStateChanged = null;
    if (_listenerAttached) {
      _controller.removeListener(_handleValueChanged);
      _listenerAttached = false;
    }
    await _controller.dispose();
  }
}
