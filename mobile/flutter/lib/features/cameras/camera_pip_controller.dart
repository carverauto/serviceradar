import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// PiP playback mode matching native bridge capabilities.
enum CameraPipMode { webrtc, hls }

/// Lifecycle phase of Picture-in-Picture presentation.
enum CameraPipPhase { inactive, entering, active }

/// Native Picture-in-Picture event kinds emitted over `com.serviceradar.mobile/pip`.
enum CameraPipEventType { active, restored, stopped }

/// Current camera playback metadata forwarded to the native PiP bridge.
@immutable
class CameraPipPlaybackContext {
  const CameraPipPlaybackContext({
    required this.mode,
    this.textureId,
    this.playlistUri,
    this.position = Duration.zero,
    this.isPlaying = true,
    this.aspectRatioWidth = 16,
    this.aspectRatioHeight = 9,
  });

  final CameraPipMode mode;
  final int? textureId;
  final Uri? playlistUri;
  final Duration position;
  final bool isPlaying;
  final int aspectRatioWidth;
  final int aspectRatioHeight;

  Map<String, Object?> toWireMap({bool? autoEnterAllowed}) => <String, Object?>{
    'mode': mode.name,
    'textureId': ?textureId,
    if (playlistUri != null) 'playlistUrl': playlistUri.toString(),
    'positionMs': position.inMilliseconds,
    'isPlaying': isPlaying,
    'aspectRatioWidth': aspectRatioWidth,
    'aspectRatioHeight': aspectRatioHeight,
    'autoEnterAllowed': ?autoEnterAllowed,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CameraPipPlaybackContext &&
          mode == other.mode &&
          textureId == other.textureId &&
          playlistUri == other.playlistUri &&
          position == other.position &&
          isPlaying == other.isPlaying &&
          aspectRatioWidth == other.aspectRatioWidth &&
          aspectRatioHeight == other.aspectRatioHeight;

  @override
  int get hashCode => Object.hash(
    mode,
    textureId,
    playlistUri,
    position,
    isPlaying,
    aspectRatioWidth,
    aspectRatioHeight,
  );
}

/// Event emitted from native iOS/Android PiP controllers to Dart.
@immutable
class CameraPipEvent {
  const CameraPipEvent({
    required this.type,
    this.inPipWindow = false,
    this.position,
    this.isPlaying,
  });

  final CameraPipEventType type;

  /// True when the Flutter Activity itself is rendered inside a shrunk PiP
  /// window (Android), false when native PiP uses a floating system overlay
  /// (iOS).
  final bool inPipWindow;
  final Duration? position;
  final bool? isPlaying;

  static CameraPipEvent? fromChannelArgs(Object? raw) {
    if (raw is! Map) return null;
    final type = switch (raw['event']) {
      'active' => CameraPipEventType.active,
      'restored' => CameraPipEventType.restored,
      'stopped' => CameraPipEventType.stopped,
      _ => null,
    };
    if (type == null) return null;
    final posRaw = raw['positionMs'];
    final position = posRaw is num && posRaw >= 0
        ? Duration(milliseconds: posRaw.toInt())
        : null;
    final playingRaw = raw['isPlaying'];
    final isPlaying = playingRaw is bool ? playingRaw : null;
    final inPipWindow = raw['inPipWindow'] == true;
    return CameraPipEvent(
      type: type,
      inPipWindow: inPipWindow,
      position: position,
      isPlaying: isPlaying,
    );
  }
}

/// Platform bridge abstraction for Picture-in-Picture controls.
abstract interface class CameraPipBridge {
  Future<bool> isSupported();
  Future<bool> enterPiP(CameraPipPlaybackContext context);
  Future<void> updatePiPState(
    CameraPipPlaybackContext? context, {
    required bool autoEnterAllowed,
  });
  Future<void> exitPiP();
  void setEventHandler(void Function(CameraPipEvent event)? handler);
  void dispose();
}

/// Production [CameraPipBridge] over `MethodChannel('com.serviceradar.mobile/pip')`.
class MethodChannelCameraPipBridge implements CameraPipBridge {
  MethodChannelCameraPipBridge([MethodChannel? channel])
    : _channel = channel ?? const MethodChannel(channelName) {
    _channel.setMethodCallHandler(_handleMethodCall);
  }

  static const String channelName = 'com.serviceradar.mobile/pip';

  final MethodChannel _channel;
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

  @override
  void setEventHandler(void Function(CameraPipEvent event)? handler) {
    _handler = handler;
  }

  @override
  Future<bool> isSupported() async {
    try {
      return await _channel.invokeMethod<bool>('isSupported') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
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

  @override
  Future<void> updatePiPState(
    CameraPipPlaybackContext? context, {
    required bool autoEnterAllowed,
  }) async {
    try {
      await _channel.invokeMethod<void>(
        'updatePiPState',
        context?.toWireMap(autoEnterAllowed: autoEnterAllowed) ??
            <String, Object?>{'autoEnterAllowed': autoEnterAllowed},
      );
    } on MissingPluginException {
      // No-op on unsupported platforms / headless tests.
    } on PlatformException {
      // Best-effort state sync.
    }
  }

  @override
  Future<void> exitPiP() async {
    try {
      await _channel.invokeMethod<void>('exitPiP');
    } on MissingPluginException {
      // No-op on unsupported platforms / headless tests.
    } on PlatformException {
      // Best-effort exit.
    }
  }

  @override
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
  CameraPipController({CameraPipBridge? bridge})
    : _bridge = bridge ?? MethodChannelCameraPipBridge() {
    _bridge.setEventHandler(_handleNativeEvent);
  }

  final CameraPipBridge _bridge;
  final Set<void Function(CameraPipEvent event)> _eventListeners = {};

  bool _disposed = false;
  bool _isSupported = false;
  bool _supportChecked = false;
  Future<bool>? _supportCheckInFlight;
  CameraPipPhase _phase = CameraPipPhase.inactive;
  bool _isInPipWindow = false;
  CameraPipPlaybackContext? _context;
  CameraPipEvent? _lastEvent;

  bool get isSupported => _isSupported;
  bool get supportChecked => _supportChecked;
  CameraPipPhase get phase => _phase;
  bool get isPipActive => _phase == CameraPipPhase.active;
  bool get isPipActiveOrEntering =>
      _phase == CameraPipPhase.active || _phase == CameraPipPhase.entering;
  bool get isInPipWindow => _isInPipWindow;
  CameraPipPlaybackContext? get playbackContext => _context;
  CameraPipEvent? get lastEvent => _lastEvent;

  void addEventListener(void Function(CameraPipEvent event) listener) {
    _eventListeners.add(listener);
  }

  void removeEventListener(void Function(CameraPipEvent event) listener) {
    _eventListeners.remove(listener);
  }

  /// Queries platform PiP availability once and caches the result.
  Future<bool> checkSupport({bool forceRefresh = false}) {
    if (_disposed) return Future.value(false);
    if (_supportChecked && !forceRefresh) return Future.value(_isSupported);
    final existing = _supportCheckInFlight;
    if (existing != null) return existing;

    late final Future<bool> check;
    check = _bridge
        .isSupported()
        .then((supported) {
          if (!_disposed && (_isSupported != supported || !_supportChecked)) {
            _isSupported = supported;
            _supportChecked = true;
            notifyListeners();
          } else {
            _supportChecked = true;
          }
          return _isSupported;
        })
        .whenComplete(() {
          if (identical(_supportCheckInFlight, check)) {
            _supportCheckInFlight = null;
          }
        });
    _supportCheckInFlight = check;
    return check;
  }

  /// Keeps the native PiP controller informed of the active camera playback
  /// source so Android `onUserLeaveHint` / `setAutoEnterEnabled` stay current
  /// and active iOS PiP sessions can follow WebRTC track swaps or HLS ticket
  /// renewals. Note that on iOS, Flutter renders via platform textures rather
  /// than an inline `AVPlayerLayer`, so PiP entry is triggered explicitly via
  /// [enterPiP] (after which `canStartPictureInPictureAutomaticallyFromInline`
  /// applies to the active native layer).
  Future<void> updatePlaybackContext(
    CameraPipPlaybackContext? context, {
    bool autoEnterAllowed = false,
  }) async {
    if (_disposed) return;
    _context = context;
    await _bridge.updatePiPState(
      context,
      autoEnterAllowed: autoEnterAllowed && context != null,
    );
  }

  /// Requests native Picture-in-Picture entry for [context].
  Future<bool> enterPiP(CameraPipPlaybackContext context) async {
    if (_disposed) return false;
    _context = context;
    if (_phase == CameraPipPhase.active) return true;
    _lastEvent = null;
    _phase = CameraPipPhase.entering;
    notifyListeners();

    final entered = await _bridge.enterPiP(context);
    if (_disposed) return false;
    if (!entered && _phase == CameraPipPhase.entering) {
      _phase = CameraPipPhase.inactive;
      _isInPipWindow = false;
      notifyListeners();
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
    _lastEvent = event;
    switch (event.type) {
      case CameraPipEventType.active:
        _phase = CameraPipPhase.active;
        _isInPipWindow = event.inPipWindow;
      case CameraPipEventType.restored:
      case CameraPipEventType.stopped:
        _phase = CameraPipPhase.inactive;
        _isInPipWindow = false;
    }
    notifyListeners();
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
