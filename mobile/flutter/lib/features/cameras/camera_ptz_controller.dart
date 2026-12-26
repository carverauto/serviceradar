import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'camera_api.dart';
import 'camera_models.dart';

/// Default press-and-hold heartbeat interval matching the server `PtzSession` contract.
const Duration defaultPtzHoldInterval = Duration(milliseconds: 250);

/// Manages PTZ status, press-and-hold movement heartbeats, presets, and
/// graceful release for a single camera source.
class CameraPtzController extends ChangeNotifier {
  CameraPtzController({
    required this.api,
    required this.cameraSourceId,
    this.initialCapabilities,
    this.holdInterval = defaultPtzHoldInterval,
  });

  final CameraApi api;
  final String cameraSourceId;
  final CameraPtzCapabilities? initialCapabilities;
  final Duration holdInterval;

  bool _isLoading = false;
  bool _prepared = false;
  bool _busy = false;
  bool _moving = false;
  bool _routeMissing = false;
  bool _unsupported = false;
  bool _isControlledByMe = false;
  bool _disposed = false;

  CameraPtzStatus? _status;
  CameraPtzCapabilities? _capabilities;
  List<CameraPtzPreset> _presets = const [];
  String? _controllerName;
  String? _activeDirection;
  String? _activeHoldId;
  String? _notice;

  Timer? _holdTimer;
  Future<void> _commandChain = Future<void>.value();
  int _holdGeneration = 0;
  int _holdCounter = 0;
  int _teardownEpoch = 0;
  int _pendingAcquisitions = 0;

  bool get isLoading => _isLoading;
  bool get prepared => _prepared;
  bool get busy => _busy;
  bool get moving => _moving;
  bool get routeMissing => _routeMissing;
  bool get unsupported => _unsupported;
  bool get isControlledByMe => _isControlledByMe;

  CameraPtzStatus? get status => _status;

  CameraPtzCapabilities get capabilities =>
      _capabilities ?? initialCapabilities ?? const CameraPtzCapabilities();

  bool get isSupported =>
      !_routeMissing &&
      !_unsupported &&
      ((_status?.supported ?? false) || capabilities.isSupported);

  bool get hasControlSurface {
    if (_routeMissing || _unsupported) return false;
    return capabilities.isSupported || _presets.isNotEmpty;
  }

  List<CameraPtzPreset> get presets => _presets;
  String? get controllerName => _controllerName;
  String? get activeDirection => _activeDirection;
  String? get notice => _notice;

  /// Loads PTZ capabilities, presets, and active controller once.
  ///
  /// When [silent] is `true` (used for background capability probing), errors
  /// such as HTTP 404 or `ptz_unsupported` update [routeMissing]/[unsupported]
  /// without setting a user-facing [notice].
  Future<void> prepare({bool force = false, bool silent = false}) async {
    if (_disposed || _routeMissing || _unsupported) return;
    if (!force && (_prepared || _isLoading)) return;

    _isLoading = true;
    _notice = null;
    _notify();

    try {
      final status = await api.fetchPtzStatus(cameraSourceId);
      if (_disposed) return;
      _prepared = true;
      _routeMissing = false;
      _status = status;
      if (status.capabilities.isSupported) {
        _capabilities = status.capabilities;
      }
      _presets = status.presets;
      _controllerName = status.controllerName;
      _isControlledByMe = status.isControlledByMe;
      _unsupported =
          !status.supported &&
          !status.capabilities.isSupported &&
          status.presets.isEmpty;
    } on CameraApiException catch (error) {
      if (_disposed) return;
      _prepared = true;
      if (_isRouteMissing(error)) {
        _routeMissing = true;
      } else if (error.code == 'ptz_unsupported' || error.code == 'not_found') {
        _unsupported = true;
      }
      if (!silent) {
        _notice = error.userMessage;
      }
    } on Object {
      if (_disposed) return;
      _prepared = true;
      if (!silent) {
        _notice = 'Could not load PTZ status.';
      }
    } finally {
      _isLoading = false;
      _notify();
    }
  }

  /// Starts a continuous PTZ move and sends `ptzHold` every [holdInterval].
  Future<void> startMove({int pan = 0, int tilt = 0, int zoom = 0}) async {
    if (_disposed || _routeMissing || _unsupported) return;
    if (pan == 0 && tilt == 0 && zoom == 0) {
      await stopMove();
      return;
    }

    _cancelHoldTimer();
    final gen = ++_holdGeneration;
    final holdId = 'ptz-${++_holdCounter}';
    _activeHoldId = holdId;
    _moving = true;
    _activeDirection = _directionLabel(pan: pan, tilt: tilt, zoom: zoom);
    _busy = true;
    _notice = null;
    _notify();

    try {
      final sent = await _acquire(() async {
        if (!_isCurrentHold(gen, holdId)) return false;
        await api.ptzMove(
          cameraSourceId,
          holdId: holdId,
          pan: pan,
          tilt: tilt,
          zoom: zoom,
        );
        _isControlledByMe = true;
        return true;
      });
      if (!sent) return;
      if (!_isCurrentHold(gen, holdId)) return;
      _holdTimer = Timer.periodic(
        holdInterval,
        (_) => unawaited(_sendHold(gen, holdId)),
      );
    } on CameraApiException catch (error) {
      _applyOwnershipError(error);
      if (!_isCurrentHold(gen, holdId)) return;
      _handleHoldFailure(
        error.userMessage,
        isRouteMissing: _isRouteMissing(error),
      );
    } on Object {
      if (!_isCurrentHold(gen, holdId)) return;
      _handleHoldFailure('Could not move camera.', isRouteMissing: false);
    } finally {
      if (_isCurrentHold(gen, holdId) || _holdGeneration == gen) {
        _busy = false;
        _notify();
      }
    }
  }

  /// Cancels the hold heartbeat immediately and sends `ptzStop`.
  Future<void> stopMove() async {
    _cancelHoldTimer();
    _holdGeneration++;
    final wasMoving = _moving || _activeHoldId != null;
    _moving = false;
    _activeHoldId = null;
    _activeDirection = null;
    _busy = false;
    _notify();

    if (!wasMoving) return;
    try {
      await _enqueue(() async {
        if (_routeMissing) return;
        await api.ptzStop(cameraSourceId);
      });
    } on CameraApiException catch (error) {
      _applyOwnershipError(error);
      if (_isRouteMissing(error)) {
        _routeMissing = true;
        _notice = error.userMessage;
        _notify();
      }
    } on Object {
      // Best-effort stop; server session also stops on hold timeout.
    }
  }

  /// Stops any active move and commands the camera to a saved preset.
  Future<void> goToPreset(String presetId) async {
    final trimmed = presetId.trim();
    if (_disposed || _routeMissing || trimmed.isEmpty) return;
    if (_moving || _activeHoldId != null) {
      await stopMove();
    }
    if (_disposed || _routeMissing) return;

    _busy = true;
    _notice = null;
    _notify();

    final epoch = _teardownEpoch;
    try {
      await _acquire(() async {
        if (_disposed || epoch != _teardownEpoch) return;
        await api.ptzPreset(cameraSourceId, presetId: trimmed);
        _isControlledByMe = true;
      });
    } on CameraApiException catch (error) {
      if (_disposed) return;
      _applyOwnershipError(error);
      if (_isRouteMissing(error)) _routeMissing = true;
      if (error.code == 'preset_not_found') {
        _presets = _presets.where((preset) => preset.id != trimmed).toList();
      }
      _notice = error.userMessage;
    } on Object {
      if (_disposed) return;
      _notice = 'Could not move to preset.';
    } finally {
      _busy = false;
      _notify();
    }
  }

  /// Stops any active movement and releases control of the camera.
  Future<void> release() async {
    final teardown = _beginTeardown();
    _controllerName = null;
    _busy = false;
    _notify();
    await teardown;
  }

  Future<void> _beginTeardown() {
    _cancelHoldTimer();
    _holdGeneration++;
    _teardownEpoch++;
    final wasMoving = _moving || _activeHoldId != null;
    final hadConfirmedControl = _isControlledByMe;
    final hadPending = _pendingAcquisitions > 0;
    _moving = false;
    _activeHoldId = null;
    _activeDirection = null;
    _isControlledByMe = false;
    if (!wasMoving && !hadConfirmedControl && !hadPending) {
      return Future<void>.value();
    }
    return _sendStopAndRelease(
      wasMoving: wasMoving,
      hadConfirmedControl: hadConfirmedControl,
    );
  }

  Future<T> _acquire<T>(Future<T> Function() command) {
    _pendingAcquisitions++;
    return _enqueue(command).whenComplete(() => _pendingAcquisitions--);
  }

  Future<T> _enqueue<T>(Future<T> Function() command) {
    final result = _commandChain.then((_) => command());
    _commandChain = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  void _applyOwnershipError(CameraApiException error) {
    if (error.code == 'ptz_controlled_by_other' ||
        error.code == 'session_closed' ||
        _isRouteMissing(error)) {
      _isControlledByMe = false;
    }
  }

  Future<void> _sendHold(int gen, String holdId) async {
    if (!_isCurrentHold(gen, holdId) || _routeMissing) {
      _cancelHoldTimer();
      return;
    }
    try {
      await api.ptzHold(cameraSourceId, holdId: holdId);
    } on CameraApiException catch (error) {
      _applyOwnershipError(error);
      if (!_isCurrentHold(gen, holdId)) return;
      _handleHoldFailure(
        error.userMessage,
        isRouteMissing: _isRouteMissing(error),
      );
    } on Object {
      if (!_isCurrentHold(gen, holdId)) return;
      _handleHoldFailure('Lost PTZ hold connection.', isRouteMissing: false);
    }
  }

  void _handleHoldFailure(String message, {required bool isRouteMissing}) {
    _cancelHoldTimer();
    _moving = false;
    _activeHoldId = null;
    _activeDirection = null;
    _busy = false;
    if (isRouteMissing) _routeMissing = true;
    _notice = message;
    _notify();
  }

  Future<void> _sendStopAndRelease({
    required bool wasMoving,
    required bool hadConfirmedControl,
  }) async {
    try {
      await _enqueue(() async {
        if (_routeMissing) return;
        if (!wasMoving && !hadConfirmedControl && !_isControlledByMe) return;
        if (wasMoving) {
          try {
            await api.ptzStop(cameraSourceId);
          } on Object {
            // Continue to release below.
          }
        }
        await api.ptzRelease(cameraSourceId);
        _isControlledByMe = false;
        _controllerName = null;
      });
      _notify();
    } on CameraApiException catch (error) {
      if (!_disposed && _isRouteMissing(error)) {
        _routeMissing = true;
        _notice = error.userMessage;
        _notify();
      }
    } on Object {
      // Ignore release errors on teardown; server lease expires automatically.
    }
  }

  bool _isCurrentHold(int gen, String holdId) =>
      !_disposed && _holdGeneration == gen && _activeHoldId == holdId;

  bool _isRouteMissing(CameraApiException error) =>
      error.code == 'ptz_route_missing';

  void _cancelHoldTimer() {
    _holdTimer?.cancel();
    _holdTimer = null;
  }

  void _notify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  static String _directionLabel({
    required int pan,
    required int tilt,
    required int zoom,
  }) {
    if (tilt > 0) return 'up';
    if (tilt < 0) return 'down';
    if (pan < 0) return 'left';
    if (pan > 0) return 'right';
    if (zoom > 0) return 'zoom_in';
    if (zoom < 0) return 'zoom_out';
    return 'move';
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    unawaited(_beginTeardown());
    super.dispose();
  }
}
