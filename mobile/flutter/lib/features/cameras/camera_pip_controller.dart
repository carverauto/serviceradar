import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// PiP playback mode matching native bridge capabilities.
enum CameraPipMode { webrtc, hls }

/// Lifecycle phase of Picture-in-Picture presentation.
enum CameraPipPhase { inactive, entering, active }

/// Native Picture-in-Picture event kinds emitted over `com.serviceradar.mobile/pip`.
///
/// [progress], [ended] and [failed] report native iOS HLS playback while the
/// floating PiP player drives recorded footage; they do not change the PiP
/// phase.
enum CameraPipEventType { active, restored, stopped, progress, ended, failed }

/// Current camera playback metadata forwarded to the native PiP bridge.
@immutable
class CameraPipPlaybackContext {
  const CameraPipPlaybackContext({
    required this.mode,
    this.textureId,
    this.playlistUri,
    this.position = Duration.zero,
    this.isPlaying = true,
  });

  final CameraPipMode mode;
  final int? textureId;
  final Uri? playlistUri;
  final Duration position;
  final bool isPlaying;

  Map<String, Object?> toWireMap() => <String, Object?>{
    'mode': mode.name,
    'textureId': ?textureId,
    if (playlistUri != null) 'playlistUrl': playlistUri.toString(),
    'positionMs': position.inMilliseconds,
    'isPlaying': isPlaying,
  };
}

/// Event emitted from native iOS/Android PiP controllers to Dart.
@immutable
class CameraPipEvent {
  const CameraPipEvent({
    required this.type,
    this.inPipWindow = false,
    this.position,
    this.isPlaying,
    this.playIntent,
    this.isAuthError = false,
    this.playlistUri,
  });

  final CameraPipEventType type;

  /// True when the Flutter Activity itself is rendered inside a shrunk PiP
  /// window (Android), false when native PiP uses a floating system overlay
  /// (iOS).
  final bool inPipWindow;
  final Duration? position;
  final bool? isPlaying;

  /// Native iOS HLS operator play intent, kept apart from [isPlaying]: it
  /// changes only on an explicit play or pause, never when the player stops
  /// on its own at the end of an item or on a failure.
  final bool? playIntent;

  /// For [CameraPipEventType.failed]: true when the native player was refused
  /// by the server (expired or revoked ticket), so the window is renewable.
  final bool isAuthError;

  /// Playlist of the native iOS HLS item that [position], [isPlaying] and the
  /// event itself describe; null when the event is not tied to a native HLS
  /// item.
  final Uri? playlistUri;

  static CameraPipEvent? fromChannelArgs(Object? raw) {
    if (raw is! Map) return null;
    final type = switch (raw['event']) {
      'active' => CameraPipEventType.active,
      'restored' => CameraPipEventType.restored,
      'stopped' => CameraPipEventType.stopped,
      'progress' => CameraPipEventType.progress,
      'ended' => CameraPipEventType.ended,
      'failed' => CameraPipEventType.failed,
      _ => null,
    };
    if (type == null) return null;
    final posRaw = raw['positionMs'];
    final position = posRaw is num && posRaw >= 0
        ? Duration(milliseconds: posRaw.toInt())
        : null;
    final playingRaw = raw['isPlaying'];
    final isPlaying = playingRaw is bool ? playingRaw : null;
    final intentRaw = raw['playIntent'];
    final inPipWindow = raw['inPipWindow'] == true;
    final playlistRaw = raw['playlistUrl'];
    return CameraPipEvent(
      type: type,
      inPipWindow: inPipWindow,
      position: position,
      isPlaying: isPlaying,
      playIntent: intentRaw is bool ? intentRaw : null,
      isAuthError: raw['authError'] == true,
      playlistUri: playlistRaw is String ? Uri.tryParse(playlistRaw) : null,
    );
  }
}

/// Platform bridge over `MethodChannel('com.serviceradar.mobile/pip')`.
class MethodChannelCameraPipBridge {
  MethodChannelCameraPipBridge() {
    _channel.setMethodCallHandler(_handleMethodCall);
  }

  static const String channelName = 'com.serviceradar.mobile/pip';

  final MethodChannel _channel = const MethodChannel(channelName);
  void Function(CameraPipEvent event)? _handler;
  bool _disposed = false;

  Future<Object?> _handleMethodCall(MethodCall call) async {
    if (_disposed) return null;
    if (call.method == 'onPipEvent') {
      final event = CameraPipEvent.fromChannelArgs(call.arguments);
      if (event != null) {
        _handler?.call(event);
      }
    }
    return null;
  }

  void setEventHandler(void Function(CameraPipEvent event)? handler) {
    _handler = handler;
  }

  Future<bool> isSupported() async {
    try {
      return await _channel.invokeMethod<bool>('isSupported') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<bool> enterPiP(CameraPipPlaybackContext context) async {
    try {
      return await _channel.invokeMethod<bool>(
            'enterPiP',
            context.toWireMap(),
          ) ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<void> updatePiPState(
    CameraPipPlaybackContext? context, {
    required bool autoEnterAllowed,
  }) async {
    try {
      await _channel.invokeMethod<void>(
        'updatePiPState',
        context?.toWireMap() ??
            <String, Object?>{'autoEnterAllowed': autoEnterAllowed},
      );
    } on MissingPluginException {
      // No-op on unsupported platforms / headless tests.
    } on PlatformException {
      // Best-effort state sync.
    }
  }

  Future<void> exitPiP() async {
    try {
      await _channel.invokeMethod<void>('exitPiP');
    } on MissingPluginException {
      // No-op on unsupported platforms / headless tests.
    } on PlatformException {
      // Best-effort exit.
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _handler = null;
    _channel.setMethodCallHandler(null);
  }
}

/// Coordinates Picture-in-Picture state across [CameraDetailScreen],
/// [ServiceRadarRouterView], and [AppLockController].
class CameraPipController extends ChangeNotifier {
  CameraPipController() {
    _bridge.setEventHandler(_handleNativeEvent);
  }

  final MethodChannelCameraPipBridge _bridge = MethodChannelCameraPipBridge();
  final Set<void Function(CameraPipEvent event)> _eventListeners = {};

  bool _disposed = false;
  bool _isSupported = false;
  Future<bool>? _supportCheck;
  CameraPipPhase _phase = CameraPipPhase.inactive;
  bool _isInPipWindow = false;
  CameraPipEvent? _lastEvent;

  bool get isSupported => _isSupported;
  CameraPipPhase get phase => _phase;
  bool get isPipActive => _phase == CameraPipPhase.active;
  bool get isPipActiveOrEntering =>
      _phase == CameraPipPhase.active || _phase == CameraPipPhase.entering;
  bool get isInPipWindow => _isInPipWindow;
  CameraPipEvent? get lastEvent => _lastEvent;

  void addEventListener(void Function(CameraPipEvent event) listener) {
    _eventListeners.add(listener);
  }

  void removeEventListener(void Function(CameraPipEvent event) listener) {
    _eventListeners.remove(listener);
  }

  /// Queries platform PiP availability once and caches the result.
  Future<bool> checkSupport() {
    if (_disposed) return Future.value(false);
    return _supportCheck ??= _bridge.isSupported().then((supported) {
      if (!_disposed && supported != _isSupported) {
        _isSupported = supported;
        notifyListeners();
      }
      return supported;
    });
  }

  /// Keeps the native PiP controller informed of the active camera playback
  /// source so Android `onUserLeaveHint` / `setAutoEnterEnabled` stay current
  /// and active iOS HLS PiP sessions follow recording window and ticket
  /// changes. iOS PiP is entered only explicitly via [enterPiP]; Android only
  /// enters automatically.
  Future<void> updatePlaybackContext(
    CameraPipPlaybackContext? context, {
    bool autoEnterAllowed = false,
  }) async {
    if (_disposed) return;
    await _bridge.updatePiPState(context, autoEnterAllowed: autoEnterAllowed);
  }

  /// Requests native Picture-in-Picture entry for [context].
  Future<bool> enterPiP(CameraPipPlaybackContext context) async {
    if (_disposed) return false;
    if (_phase == CameraPipPhase.active) return true;
    if (_phase == CameraPipPhase.entering) return false;
    _lastEvent = null;
    _phase = CameraPipPhase.entering;
    notifyListeners();

    final entered = await _bridge.enterPiP(context);
    if (_disposed) return false;
    if (!entered && _phase == CameraPipPhase.entering) {
      _handleNativeEvent(
        const CameraPipEvent(type: CameraPipEventType.stopped),
      );
    }
    return entered;
  }

  /// Exits Picture-in-Picture if active or clears pending entry.
  Future<void> exitPiP() async {
    if (_disposed) return;
    final wasActiveOrEntering = isPipActiveOrEntering;
    _lastEvent = null;
    _phase = CameraPipPhase.inactive;
    _isInPipWindow = false;
    await _bridge.exitPiP();
    if (!_disposed && wasActiveOrEntering) {
      notifyListeners();
    }
  }

  void _handleNativeEvent(CameraPipEvent event) {
    if (_disposed) return;
    switch (event.type) {
      case CameraPipEventType.active:
        _lastEvent = event;
        _phase = CameraPipPhase.active;
        _isInPipWindow = event.inPipWindow;
        notifyListeners();
      case CameraPipEventType.restored:
      case CameraPipEventType.stopped:
        _lastEvent = event;
        _phase = CameraPipPhase.inactive;
        _isInPipWindow = false;
        notifyListeners();
      case CameraPipEventType.progress:
      case CameraPipEventType.ended:
      case CameraPipEventType.failed:
        break;
    }
    for (final listener in List<void Function(CameraPipEvent)>.of(
      _eventListeners,
    )) {
      listener(event);
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _eventListeners.clear();
    _bridge.dispose();
    super.dispose();
  }
}
