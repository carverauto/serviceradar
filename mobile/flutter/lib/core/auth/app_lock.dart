import 'dart:async';

import 'package:flutter/services.dart';
import 'package:local_auth/local_auth.dart';

/// Clock abstraction enabling deterministic tests and scenario replay.
abstract interface class Clock {
  DateTime now();
}

class SystemClock implements Clock {
  const SystemClock();
  @override
  DateTime now() => DateTime.now().toUtc();
}

/// Abstract device biometric / passcode authentication provider.
abstract interface class DeviceAuthProvider {
  Future<bool> authenticate({required String reason});
}

class LocalAuthDeviceAuthProvider implements DeviceAuthProvider {
  LocalAuthDeviceAuthProvider([LocalAuthentication? auth])
    : _auth = auth ?? LocalAuthentication();

  final LocalAuthentication _auth;

  @override
  Future<bool> authenticate({required String reason}) async {
    try {
      return await _auth.authenticate(
        localizedReason: reason,
        biometricOnly: false,
        persistAcrossBackgrounding: true,
      );
    } on LocalAuthException {
      return false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }
}

/// Manages app-lock timeout, backgrounding, restarts, and the iron-rule request
/// gate guaranteeing zero network traffic while the app is locked.
class AppLockController {
  AppLockController({
    required this._authProvider,
    this._clock = const SystemClock(),
    int? initialTimeoutSeconds,
  }) : _timeoutSeconds = initialTimeoutSeconds;

  final DeviceAuthProvider _authProvider;
  final Clock _clock;

  int? _timeoutSeconds;
  DateTime? _backgroundedAt;
  bool _isLocked = false;
  bool _isHydrating = false;
  bool _isPipActive = false;
  final List<Completer<void>> _unlockWaiters = [];

  int? get lockAfterSeconds => _timeoutSeconds;
  bool get isLocked => _isLocked;
  bool get isEnabled => _timeoutSeconds != null;
  bool get isPipActive => _isPipActive;

  /// True between [beginHydration] and [completeHydration]; the app is held
  /// locked so no request leaves before the persisted lock setting is known.
  bool get isHydrating => _isHydrating;

  /// Fails closed on cold start until the persisted timeout is loaded.
  void beginHydration() {
    _isHydrating = true;
    _isLocked = true;
  }

  /// Applies the persisted [timeoutSeconds] after a cold start: stays locked
  /// when app lock is enabled, otherwise releases queued requests.
  void completeHydration(int? timeoutSeconds) {
    final timeout = (timeoutSeconds != null && timeoutSeconds >= 0)
        ? timeoutSeconds
        : null;
    _isHydrating = false;
    _timeoutSeconds = timeout;
    if (timeout == null) {
      _releaseWaiters();
    } else {
      onRestart();
    }
  }

  void setLockAfterSeconds(int? seconds) {
    if (seconds != null && seconds < 0) {
      throw ArgumentError.value(seconds, 'seconds', 'Must be >= 0 or null');
    }
    _timeoutSeconds = seconds;
    if (seconds == null && _isLocked) {
      _releaseWaiters();
    }
  }

  /// Marks the app as locked immediately without prompting.
  void lock() {
    _isLocked = true;
  }

  /// Tracks whether Picture-in-Picture is actively presenting video.
  ///
  /// Active PiP never locks the app by itself, so Android does not render
  /// [AppLockScreen] inside the shrunk PiP window, but time spent away from
  /// the app still counts toward the lock timeout and returning to the app
  /// while PiP keeps playing is evaluated like any other foregrounding.
  ///
  /// When PiP ends, the lock timeout is evaluated against the time away: a
  /// restore straight into the app ([isAppInBackground] false) locks at once
  /// when the timeout has lapsed (always when [lockAfterSeconds] is `0`), and
  /// a dismissal while the app stays backgrounded keeps the background timer
  /// running from when the app was left.
  void setPipActive(
    bool active, {
    bool isAppInBackground = false,
    DateTime? at,
  }) {
    _isPipActive = active;
    if (active || _isLocked) return;
    if (isAppInBackground) {
      _armBackgroundLock(at);
    } else {
      onForeground(at);
    }
  }

  void _armBackgroundLock(DateTime? at) {
    _backgroundedAt ??= (at ?? _clock.now()).toUtc();
    if (_timeoutSeconds == 0) {
      _isLocked = true;
    }
  }

  /// Called when the app moves into the background.
  void onBackground([DateTime? at]) {
    if (_isLocked) return;
    _backgroundedAt ??= (at ?? _clock.now()).toUtc();
  }

  /// Evaluates background duration on foregrounding and returns whether the app
  /// is now locked.
  bool onForeground([DateTime? at, Duration? explicitElapsed]) {
    final backgroundedAt = _backgroundedAt;
    if (explicitElapsed == null && backgroundedAt == null) return _isLocked;
    final now = (at ?? _clock.now()).toUtc();
    final elapsed = explicitElapsed ?? now.difference(backgroundedAt!);
    _backgroundedAt = null;
    if (shouldLockForBackground(elapsed)) {
      _isLocked = true;
    }
    return _isLocked;
  }

  /// Evaluates whether [elapsed] time away triggers a lock.
  bool shouldLockForBackground(Duration elapsed) {
    final timeout = _timeoutSeconds;
    if (timeout == null) return false;
    return elapsed >= Duration(seconds: timeout);
  }

  /// Called after process restart; locks immediately when app lock is enabled.
  void onRestart() {
    _backgroundedAt = null;
    _isPipActive = false;
    if (_timeoutSeconds != null) {
      _isLocked = true;
    }
  }

  /// Attempts biometric/passcode unlock; releases queued work only on success.
  Future<bool> unlock({String reason = 'Unlock ServiceRadar'}) async {
    if (!_isLocked) return true;
    if (_isHydrating) return false;
    final authenticated = await _authProvider.authenticate(reason: reason);
    if (!authenticated) return false;
    _releaseWaiters();
    return true;
  }

  /// Waits until the app is unlocked (completes immediately if already unlocked).
  Future<void> waitUntilUnlocked() {
    if (!_isLocked) return Future.value();
    final waiter = Completer<void>();
    _unlockWaiters.add(waiter);
    return waiter.future;
  }

  /// Iron rule: a locked app sends ZERO network requests.
  ///
  /// Delays invoking [action] until unlocked. If the app locks while [action]
  /// is already in flight, the response completes normally so the caller can
  /// keep it, while any subsequent gated request waits until unlock.
  Future<T> runWhenUnlocked<T>(Future<T> Function() action) async {
    while (_isLocked) {
      await waitUntilUnlocked();
    }
    return action();
  }

  void _releaseWaiters() {
    _isLocked = false;
    _backgroundedAt = null;
    final pending = List<Completer<void>>.of(_unlockWaiters);
    _unlockWaiters.clear();
    for (final waiter in pending) {
      if (!waiter.isCompleted) waiter.complete();
    }
  }
}
