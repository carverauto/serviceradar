import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:material_ui/material_ui.dart';

import 'camera_api.dart';
import 'camera_models.dart';

const String liveOffMessage = 'Live view is turned off on this installation.';

final RegExp _h264RtpmapPattern = RegExp(
  r'^a=rtpmap:(\d+)\s+H264(?:/|$)',
  caseSensitive: false,
);
final RegExp _fmtpPattern = RegExp(
  r'^a=fmtp:(\d+)\s+(.+)$',
  caseSensitive: false,
);

/// Aligns H.264 `a=fmtp:<pt>` lines in [answerSdp] with [offerSdp] for any
/// H.264 payload type negotiated by both peers.
///
/// iOS VideoToolbox WebRTC answers often advertise a higher decoding level
/// (e.g. `profile-level-id=42e034`) or extra flags (`sps-pps-idr-in-keyframe=1`)
/// than the server's Constrained Baseline `42e01f` offer. `ExWebRTC` compares
/// `sdp_fmtp_line` with exact struct equality during codec intersection, which
/// otherwise produces `codecs: []` and crashes the server sink on first frame.
String alignH264AnswerFmtp(String offerSdp, String answerSdp) {
  if (offerSdp.isEmpty || answerSdp.isEmpty) return answerSdp;

  final offerLines = offerSdp.split(RegExp(r'\r?\n'));
  final offerH264Pts = <String>{};
  for (final line in offerLines) {
    final match = _h264RtpmapPattern.firstMatch(line);
    if (match != null) offerH264Pts.add(match.group(1)!);
  }
  if (offerH264Pts.isEmpty) return answerSdp;

  final offerFmtpByPt = <String, String>{};
  for (final line in offerLines) {
    final match = _fmtpPattern.firstMatch(line);
    if (match != null && offerH264Pts.contains(match.group(1)!)) {
      offerFmtpByPt[match.group(1)!] = line;
    }
  }
  if (offerFmtpByPt.isEmpty) return answerSdp;

  final lineBreak = answerSdp.contains('\r\n') ? '\r\n' : '\n';
  final answerLines = answerSdp.split(RegExp(r'\r?\n'));
  final answerH264Pts = <String>{};
  for (final line in answerLines) {
    final match = _h264RtpmapPattern.firstMatch(line);
    if (match != null) answerH264Pts.add(match.group(1)!);
  }

  var changed = false;
  final rewritten = <String>[
    for (final line in answerLines)
      (() {
        final match = _fmtpPattern.firstMatch(line);
        if (match != null) {
          final pt = match.group(1)!;
          final offerFmtp = offerFmtpByPt[pt];
          if (offerFmtp != null &&
              answerH264Pts.contains(pt) &&
              line != offerFmtp) {
            changed = true;
            return offerFmtp;
          }
        }
        return line;
      })(),
  ];
  return changed ? rewritten.join(lineBreak) : answerSdp;
}

/// Process-wide cap on concurrent live WebRTC viewers.
class CameraLiveSessionRegistry {
  CameraLiveSessionRegistry({this.maxLocalSessions = 4});

  static final CameraLiveSessionRegistry instance = CameraLiveSessionRegistry();

  final int maxLocalSessions;
  final Set<Object> _activeOwners = {};

  int get activeCount => _activeOwners.length;

  /// Attempts to reserve a live viewer slot for [owner].
  ///
  /// Enforces `activeCount < maxLocalSessions`.
  bool tryAcquire(Object owner) {
    if (_activeOwners.contains(owner)) return true;
    if (_activeOwners.length >= maxLocalSessions) return false;
    _activeOwners.add(owner);
    return true;
  }

  /// Releases the slot held by [owner], if any.
  void release(Object owner) {
    _activeOwners.remove(owner);
  }
}

/// Optional capability implemented by native WebRTC peers exposing their
/// platform renderer texture ID for Picture-in-Picture frame mirroring.
abstract interface class PipVideoSource {
  int? get videoTextureId;
}

/// Abstract WebRTC peer wrapper so state-machine tests run without native plugins.
abstract interface class CameraWebRtcPeer {
  Future<String> acceptOfferAndCreateAnswer({
    required String offerSdp,
    required List<CameraIceServer> iceServers,
    required void Function(CameraIceCandidate) onLocalCandidate,
    required void Function(String connectionState) onConnectionState,
    required void Function() onFirstFrame,
    required void Function() onAudioTrack,
  });

  Future<void> addRemoteCandidate(CameraIceCandidate candidate);

  /// Enables or disables every current and future incoming audio track.
  Future<void> setAudioMuted(bool muted);

  Widget buildVideoView({BoxFit fit = BoxFit.contain});

  Future<void> dispose();
}

/// Factory for creating [CameraWebRtcPeer] instances.
abstract interface class CameraWebRtcPeerFactory {
  Future<CameraWebRtcPeer> create();
}

/// Android WebRTC audio configuration for muted-by-default camera monitoring.
///
/// `flutter_webrtc`'s Android `AudioSwitchManager` defaults to VoIP call mode
/// (`MODE_IN_COMMUNICATION`, `STREAM_VOICE_CALL`, and exclusive audio focus).
/// Using normal media attributes without stealing focus avoids disrupting
/// background audio or switching device volume keys into call mode.
AndroidAudioConfiguration cameraAndroidWebRtcAudioConfiguration() =>
    AndroidAudioConfiguration(
      manageAudioFocus: false,
      androidAudioMode: AndroidAudioMode.normal,
      androidAudioFocusMode: AndroidAudioFocusMode.gain,
      androidAudioStreamType: AndroidAudioStreamType.music,
      androidAudioAttributesUsageType: AndroidAudioAttributesUsageType.media,
      androidAudioAttributesContentType:
          AndroidAudioAttributesContentType.movie,
    );

/// Production [CameraWebRtcPeerFactory] backed by `package:flutter_webrtc`.
class FlutterWebRtcPeerFactory implements CameraWebRtcPeerFactory {
  const FlutterWebRtcPeerFactory();

  @override
  Future<CameraWebRtcPeer> create() async {
    if (defaultTargetPlatform == TargetPlatform.android) {
      final config = cameraAndroidWebRtcAudioConfiguration();
      await WebRTC.initialize(
        options: <String, dynamic>{'androidAudioConfiguration': config.toMap()},
      );
      await AndroidNativeAudioManagement.setAndroidAudioConfiguration(config);
    }
    final renderer = RTCVideoRenderer();
    await renderer.initialize();
    return _FlutterWebRtcPeer(renderer);
  }
}

class _FlutterWebRtcPeer implements CameraWebRtcPeer, PipVideoSource {
  _FlutterWebRtcPeer(this._renderer);

  final RTCVideoRenderer _renderer;
  RTCPeerConnection? _pc;
  MediaStream? _fallbackRemoteStream;
  final List<MediaStreamTrack> _audioTracks = [];
  bool _audioMuted = true;
  bool _disposed = false;
  bool _firstFrameFired = false;

  @override
  int? get videoTextureId => _disposed ? null : _renderer.textureId;

  @override
  Future<String> acceptOfferAndCreateAnswer({
    required String offerSdp,
    required List<CameraIceServer> iceServers,
    required void Function(CameraIceCandidate) onLocalCandidate,
    required void Function(String connectionState) onConnectionState,
    required void Function() onFirstFrame,
    required void Function() onAudioTrack,
  }) async {
    void adoptAudioTrack(MediaStreamTrack track) {
      _adoptAudioTrack(track);
      onAudioTrack();
    }

    void fireFirstFrame() {
      if (_firstFrameFired || _disposed) return;
      _firstFrameFired = true;
      onFirstFrame();
    }

    _renderer.onFirstFrameRendered = fireFirstFrame;

    final config = <String, Object>{
      'iceServers': iceServers.map((s) => s.toPeerConfigMap()).toList(),
      'sdpSemantics': 'unified-plan',
      'bundlePolicy': 'max-bundle',
      'rtcpMuxPolicy': 'require',
      'pruneTurnPorts': true,
      'presumeWritableWhenFullyRelayed': true,
    };
    final pc = await createPeerConnection(config);
    if (_disposed) {
      await pc.close();
      await pc.dispose();
      throw StateError('WebRTC peer disposed during setup.');
    }
    _pc = pc;

    pc.onIceCandidate = (candidate) {
      if (_disposed) return;
      final sdpCandidate = candidate.candidate;
      if (sdpCandidate == null || sdpCandidate.isEmpty) return;
      onLocalCandidate(
        CameraIceCandidate(
          candidate: sdpCandidate,
          sdpMid: candidate.sdpMid,
          sdpMLineIndex: candidate.sdpMLineIndex,
        ),
      );
    };

    pc.onConnectionState = (state) {
      if (_disposed) return;
      onConnectionState(_connectionStateName(state));
    };

    pc.onIceConnectionState = (state) {
      if (_disposed) return;
      switch (state) {
        case RTCIceConnectionState.RTCIceConnectionStateConnected:
        case RTCIceConnectionState.RTCIceConnectionStateCompleted:
          onConnectionState('connected');
        case RTCIceConnectionState.RTCIceConnectionStateFailed:
          onConnectionState('failed');
        case RTCIceConnectionState.RTCIceConnectionStateNew:
        case RTCIceConnectionState.RTCIceConnectionStateChecking:
        case RTCIceConnectionState.RTCIceConnectionStateDisconnected:
        case RTCIceConnectionState.RTCIceConnectionStateClosed:
        case RTCIceConnectionState.RTCIceConnectionStateCount:
          break;
      }
    };

    pc.onTrack = (event) {
      if (_disposed) return;
      if (event.track.kind == 'audio') {
        adoptAudioTrack(event.track);
      }
      if (event.streams.isNotEmpty) {
        final stream = event.streams.first;
        stream.getAudioTracks().forEach(adoptAudioTrack);
        _renderer.srcObject = stream;
      } else if (event.track.kind == 'video') {
        unawaited(_attachFallbackVideoTrack(event.track));
      }
    };

    await pc.setRemoteDescription(RTCSessionDescription(offerSdp, 'offer'));
    final answer = await pc.createAnswer();
    await pc.setLocalDescription(answer);
    final answerSdp = answer.sdp;
    if (answerSdp == null || answerSdp.isEmpty) {
      throw StateError('WebRTC answer SDP was empty.');
    }
    return alignH264AnswerFmtp(offerSdp, answerSdp);
  }

  @override
  Future<void> addRemoteCandidate(CameraIceCandidate candidate) async {
    final pc = _pc;
    if (pc == null || _disposed) return;
    await pc.addCandidate(
      RTCIceCandidate(
        candidate.candidate,
        candidate.sdpMid,
        candidate.sdpMLineIndex,
      ),
    );
  }

  @override
  Future<void> setAudioMuted(bool muted) async {
    _audioMuted = muted;
    for (final track in _audioTracks) {
      track.enabled = !muted;
    }
  }

  void _adoptAudioTrack(MediaStreamTrack track) {
    if (!_audioTracks.any((t) => identical(t, track) || t.id == track.id)) {
      _audioTracks.add(track);
    }
    track.enabled = !_audioMuted;
  }

  @override
  Widget buildVideoView({BoxFit fit = BoxFit.contain}) {
    final objectFit = fit == BoxFit.cover
        ? RTCVideoViewObjectFit.RTCVideoViewObjectFitCover
        : RTCVideoViewObjectFit.RTCVideoViewObjectFitContain;
    return RTCVideoView(_renderer, objectFit: objectFit);
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _audioTracks.clear();
    _renderer.onFirstFrameRendered = null;
    _renderer.srcObject = null;
    final fallbackStream = _fallbackRemoteStream;
    _fallbackRemoteStream = null;
    final pc = _pc;
    _pc = null;
    if (fallbackStream != null) {
      try {
        await fallbackStream.dispose();
      } on Object {
        // Ignore teardown errors.
      }
    }
    if (pc != null) {
      try {
        await pc.close();
      } on Object {
        // Ignore teardown errors.
      }
      try {
        await pc.dispose();
      } on Object {
        // Ignore teardown errors.
      }
    }
    try {
      await _renderer.dispose();
    } on Object {
      // Ignore teardown errors.
    }
  }

  Future<void> _attachFallbackVideoTrack(MediaStreamTrack track) async {
    final stream = await createLocalMediaStream('remote');
    if (_disposed) {
      try {
        await stream.dispose();
      } on Object {
        // Ignore teardown errors.
      }
      return;
    }
    await stream.addTrack(track);
    if (_disposed) {
      try {
        await stream.dispose();
      } on Object {
        // Ignore teardown errors.
      }
      return;
    }
    final previous = _fallbackRemoteStream;
    _fallbackRemoteStream = stream;
    _renderer.srcObject = stream;
    if (previous != null) {
      try {
        await previous.dispose();
      } on Object {
        // Ignore teardown errors.
      }
    }
  }

  String _connectionStateName(RTCPeerConnectionState state) => switch (state) {
    RTCPeerConnectionState.RTCPeerConnectionStateNew => 'new',
    RTCPeerConnectionState.RTCPeerConnectionStateConnecting => 'connecting',
    RTCPeerConnectionState.RTCPeerConnectionStateConnected => 'connected',
    RTCPeerConnectionState.RTCPeerConnectionStateDisconnected => 'disconnected',
    RTCPeerConnectionState.RTCPeerConnectionStateFailed => 'failed',
    RTCPeerConnectionState.RTCPeerConnectionStateClosed => 'closed',
  };
}

enum CameraLivePhase { idle, connecting, live, reconnecting, liveOff, ended }

/// Immutable snapshot of [CameraLiveController] state.
class CameraLiveState {
  const CameraLiveState({
    this.phase = CameraLivePhase.idle,
    this.statusLabel = 'Idle',
    this.detailMessage,
    this.resolutionLabel,
    this.canRetry = false,
    this.hasFirstFrame = false,
    this.hasAudioTrack = false,
    this.peer,
  });

  final CameraLivePhase phase;
  final String statusLabel;
  final String? detailMessage;
  final String? resolutionLabel;
  final bool canRetry;
  final bool hasFirstFrame;

  /// Whether the current peer has received an incoming audio track.
  final bool hasAudioTrack;
  final CameraWebRtcPeer? peer;

  CameraLiveState copyWith({
    CameraLivePhase? phase,
    String? statusLabel,
    String? detailMessage,
    bool clearDetailMessage = false,
    String? resolutionLabel,
    bool clearResolutionLabel = false,
    bool? canRetry,
    bool? hasFirstFrame,
    bool? hasAudioTrack,
    CameraWebRtcPeer? peer,
  }) {
    return CameraLiveState(
      phase: phase ?? this.phase,
      statusLabel: statusLabel ?? this.statusLabel,
      detailMessage: clearDetailMessage
          ? null
          : (detailMessage ?? this.detailMessage),
      resolutionLabel: clearResolutionLabel
          ? null
          : (resolutionLabel ?? this.resolutionLabel),
      canRetry: canRetry ?? this.canRetry,
      hasFirstFrame: hasFirstFrame ?? this.hasFirstFrame,
      hasAudioTrack: hasAudioTrack ?? this.hasAudioTrack,
      peer: peer ?? this.peer,
    );
  }
}

/// Manages the lifecycle of a single live camera WebRTC relay viewer.
///
/// Guarantees every opened viewer session and relay session is closed exactly
/// once (with at most one retry on transient close failure) on stop, error,
/// backgrounding without PiP, late responses, or disposal.
class CameraLiveController extends ChangeNotifier {
  CameraLiveController({
    required this.api,
    required this.cameraSourceId,
    CameraWebRtcPeerFactory? peerFactory,
    CameraLiveSessionRegistry? registry,
    this.relayPollInterval = const Duration(milliseconds: 500),
    this.relayReadyTimeout = const Duration(seconds: 30),
    this.activatingRetryDelay = const Duration(milliseconds: 150),
    this.maxActivatingRetries = 20,
    this.candidatePollInterval = const Duration(milliseconds: 250),
    this.candidateFlushDelay = const Duration(milliseconds: 25),
    this.disconnectGracePeriod = const Duration(seconds: 4),
    this.reconnectDelays = const [
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 4),
      Duration(seconds: 8),
    ],
    this.liveResetDuration = const Duration(seconds: 30),
    DateTime Function()? now,
  }) : peerFactory = peerFactory ?? const FlutterWebRtcPeerFactory(),
       registry = registry ?? CameraLiveSessionRegistry.instance,
       _now = now ?? DateTime.now;

  final CameraApi api;
  final String cameraSourceId;
  final CameraWebRtcPeerFactory peerFactory;
  final CameraLiveSessionRegistry registry;
  final Duration relayPollInterval;
  final Duration relayReadyTimeout;
  final Duration activatingRetryDelay;
  final int maxActivatingRetries;
  final Duration candidatePollInterval;
  final Duration candidateFlushDelay;
  final Duration disconnectGracePeriod;
  final List<Duration> reconnectDelays;
  final Duration liveResetDuration;
  final DateTime Function() _now;

  CameraLiveState _state = const CameraLiveState();
  CameraLiveState get state => _state;

  int _generation = 0;
  bool _disposed = false;
  int _reconnectAttempt = 0;
  bool _audioMuted = true;

  /// Whether incoming live audio is muted. Starts muted and persists across
  /// retries, reconnects, and replacement peers.
  bool get audioMuted => _audioMuted;

  int _lastTileWidth = 640;
  int _lastTileHeight = 360;
  bool _lastIsMetered = false;
  String? _lastFallbackProfileId;
  String? _lastPreferredProfileId;

  String? _activeRelayId;
  String? _activeViewerId;
  CameraWebRtcPeer? _activePeer;
  bool _iceGatheringComplete = false;
  final Set<String> _seenRemoteCandidates = {};
  final List<CameraIceCandidate> _outboundCandidates = [];

  final Set<Completer<void>> _activeWaits = {};
  final Set<Timer> _activeTimers = {};
  Timer? _candidateFlushTimer;
  Timer? _disconnectGraceTimer;
  Timer? _liveResetTimer;

  /// Starts live playback for this camera.
  Future<void> start({
    required int tileWidth,
    required int tileHeight,
    bool isMetered = false,
    String? fallbackProfileId,
    String? preferredProfileId,
  }) async {
    if (_disposed) return;
    _lastTileWidth = tileWidth;
    _lastTileHeight = tileHeight;
    _lastIsMetered = isMetered;
    _lastFallbackProfileId = fallbackProfileId;
    _lastPreferredProfileId =
        (preferredProfileId != null && preferredProfileId.isNotEmpty)
        ? preferredProfileId
        : null;
    _reconnectAttempt = 0;

    final gen = ++_generation;
    _cancelTimers();
    await _teardownCurrentAttempt(reason: 'viewer_restarted');
    if (!_isCurrent(gen)) return;

    await _runAttempt(gen);
  }

  /// Mutes or unmutes incoming live audio on the current and future peers.
  Future<void> setAudioMuted(bool muted) async {
    if (_disposed || _audioMuted == muted) return;
    _audioMuted = muted;
    notifyListeners();
    await _activePeer?.setAudioMuted(muted);
  }

  /// Retries live playback after a recoverable error.
  Future<void> retry() => start(
    tileWidth: _lastTileWidth,
    tileHeight: _lastTileHeight,
    isMetered: _lastIsMetered,
    fallbackProfileId: _lastFallbackProfileId,
    preferredProfileId: _lastPreferredProfileId,
  );

  /// Call only when backgrounding without an active or pending PiP session.
  Future<void> onBackground() => stop();

  /// Stops live playback and closes any open viewer and relay sessions.
  Future<void> stop({String reason = 'viewer_closed'}) async {
    final gen = ++_generation;
    _cancelTimers();
    await _teardownCurrentAttempt(reason: reason);
    if (!_isCurrent(gen)) return;
    registry.release(this);
    _setState(
      const CameraLiveState(
        phase: CameraLivePhase.ended,
        statusLabel: 'Ended',
        canRetry: true,
      ),
    );
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _generation++;
    _cancelTimers();
    final relayId = _activeRelayId;
    final viewerId = _activeViewerId;
    final peer = _activePeer;
    _activeRelayId = null;
    _activeViewerId = null;
    _activePeer = null;
    registry.release(this);
    unawaited(_closeViewer(relayId, viewerId));
    unawaited(_closeRelay(relayId, 'viewer_disposed'));
    if (peer != null) {
      unawaited(peer.dispose());
    }
    super.dispose();
  }

  /// Caps requested tile dimensions to 640x360 when on a metered network.
  static ({int width, int height}) effectiveTileSize({
    required int width,
    required int height,
    required bool isMetered,
  }) {
    final safeW = width > 0 ? width : 640;
    final safeH = height > 0 ? height : 360;
    if (!isMetered) return (width: safeW, height: safeH);
    const maxW = 640;
    const maxH = 360;
    if (safeW <= maxW && safeH <= maxH) return (width: safeW, height: safeH);
    final scale = math.min(maxW / safeW, maxH / safeH);
    return (
      width: math.max(1, (safeW * scale).round()),
      height: math.max(1, (safeH * scale).round()),
    );
  }

  Future<void> _runAttempt(int gen) async {
    final preferredProfileId = _lastPreferredProfileId;
    final hasPreferredProfile = preferredProfileId != null;
    final tile = effectiveTileSize(
      width: _lastTileWidth,
      height: _lastTileHeight,
      isMetered: _lastIsMetered,
    );

    _setState(
      CameraLiveState(
        phase: _reconnectAttempt > 0
            ? CameraLivePhase.reconnecting
            : CameraLivePhase.connecting,
        statusLabel: _reconnectAttempt > 0 ? 'Reconnecting' : 'Connecting',
        resolutionLabel: hasPreferredProfile
            ? null
            : '${tile.width}x${tile.height}',
      ),
    );

    if (!registry.tryAcquire(this)) {
      _setState(
        const CameraLiveState(
          phase: CameraLivePhase.ended,
          statusLabel: 'Limit reached',
          detailMessage: 'Live view limit reached. Close another live camera to start this one.',
          canRetry: true,
        ),
      );
      return;
    }

    // Start initializing the native video renderer in parallel with signaling
    // so RTCVideoRenderer setup does not add serial latency after offer arrival.
    final peerFuture = peerFactory.create().then<CameraWebRtcPeer?>(
      (peer) => peer,
      onError: (Object _) => null,
    );

    Future<void> disposeUnusedPeer() async {
      final peer = await peerFuture;
      if (peer != null && !identical(peer, _activePeer)) {
        await peer.dispose();
      }
    }

    CameraRelaySession relay;
    try {
      relay = await api.openRelaySession(
        cameraSourceId,
        tileWidth: hasPreferredProfile ? null : tile.width,
        tileHeight: hasPreferredProfile ? null : tile.height,
        streamProfileId: hasPreferredProfile
            ? preferredProfileId
            : _lastFallbackProfileId,
        includeWebRtcOffer: true,
      );
    } on CameraApiException catch (error) {
      unawaited(disposeUnusedPeer());
      if (!_isCurrent(gen)) return;
      if (_isTerminalOpenError(error.code)) {
        registry.release(this);
        _setState(
          CameraLiveState(
            phase: CameraLivePhase.ended,
            statusLabel: 'Unavailable',
            detailMessage: error.userMessage,
            canRetry: error.code != 'camera_retired',
          ),
        );
        return;
      }
      await _scheduleReconnect(gen, error.userMessage);
      return;
    } on Object {
      unawaited(disposeUnusedPeer());
      if (!_isCurrent(gen)) return;
      await _scheduleReconnect(gen, 'Could not start live video.');
      return;
    }

    if (!_isCurrent(gen)) {
      unawaited(disposeUnusedPeer());
      final preloaded = relay.preloadedWebRtcSession;
      if (preloaded != null) {
        await _closeViewer(relay.id, preloaded.viewerSessionId);
      }
      await _closeRelay(relay.id, 'viewer_closed');
      return;
    }

    _activeRelayId = relay.id;

    if (!relay.webrtcEnabled) {
      unawaited(disposeUnusedPeer());
      await _teardownCurrentAttempt(reason: 'webrtc_disabled');
      registry.release(this);
      if (!_isCurrent(gen)) return;
      _setState(
        const CameraLiveState(
          phase: CameraLivePhase.liveOff,
          statusLabel: 'Live off',
          detailMessage: liveOffMessage,
          canRetry: false,
        ),
      );
      return;
    }

    final CameraRelaySession? readyRelay;
    final CameraWebRtcSession? webrtcSession;
    final preloaded = relay.preloadedWebRtcSession;
    if (preloaded != null &&
        preloaded.offerSdp != null &&
        preloaded.offerSdp!.isNotEmpty) {
      readyRelay = relay;
      _activeViewerId = preloaded.viewerSessionId;
      webrtcSession = preloaded;
    } else {
      readyRelay = await _waitForRelayReady(gen, relay);
      if (!_isCurrent(gen) || readyRelay == null) {
        unawaited(disposeUnusedPeer());
        return;
      }
      webrtcSession = await _createWebRtcViewerWithRetry(gen, readyRelay.id);
    }
    if (!_isCurrent(gen) || webrtcSession == null) {
      unawaited(disposeUnusedPeer());
      return;
    }

    final offerSdp = webrtcSession.offerSdp;
    if (offerSdp == null || offerSdp.isEmpty) {
      unawaited(disposeUnusedPeer());
      await _scheduleReconnect(gen, 'Live offer was missing.');
      return;
    }

    _iceGatheringComplete = webrtcSession.iceGatheringState == 'complete';
    _seenRemoteCandidates.clear();
    _outboundCandidates.clear();

    final peer = await peerFuture;
    if (peer == null) {
      if (!_isCurrent(gen)) return;
      await _scheduleReconnect(gen, 'Could not initialize video player.');
      return;
    }
    if (!_isCurrent(gen)) {
      await peer.dispose();
      return;
    }
    _activePeer = peer;
    await peer.setAudioMuted(_audioMuted);
    if (!_isCurrent(gen)) return;

    final iceServers = webrtcSession.iceServers.isNotEmpty
        ? webrtcSession.iceServers
        : readyRelay.iceServers;

    final String answerSdp;
    try {
      answerSdp = await peer.acceptOfferAndCreateAnswer(
        offerSdp: offerSdp,
        iceServers: iceServers,
        onLocalCandidate: (candidate) {
          if (!_isCurrent(gen)) return;
          _enqueueOutboundCandidate(
            gen,
            readyRelay!.id,
            webrtcSession!,
            candidate,
          );
        },
        onConnectionState: (connectionState) {
          if (!_isCurrent(gen)) return;
          _handlePeerConnectionState(gen, connectionState);
        },
        onFirstFrame: () {
          if (!_isCurrent(gen)) return;
          _markLive(gen, firstFrame: true);
        },
        onAudioTrack: () {
          if (!_isCurrent(gen) || _state.hasAudioTrack) return;
          _setState(_state.copyWith(hasAudioTrack: true));
        },
      );
    } on Object {
      if (!_isCurrent(gen)) return;
      await _scheduleReconnect(gen, 'Could not negotiate live video.');
      return;
    }
    if (!_isCurrent(gen)) return;

    // Expose the peer before submitting the answer so RTCVideoView is mounted
    // before the first keyframe arrives.
    _setState(_state.copyWith(peer: peer));

    // Apply any offer-time remote candidates in parallel with submitting the
    // SDP answer so POST /answer does not wait on local candidate IPC calls.
    final initialCandidatesFuture = _addNewRemoteCandidates(
      peer,
      webrtcSession.remoteIceCandidates,
    );

    CameraWebRtcSession answerResponse;
    try {
      answerResponse = await api.submitWebRtcAnswer(
        readyRelay.id,
        webrtcSession.viewerSessionId,
        alignH264AnswerFmtp(offerSdp, answerSdp),
      );
    } on CameraApiException catch (error) {
      if (!_isCurrent(gen)) return;
      await _scheduleReconnect(gen, error.userMessage);
      return;
    } on Object {
      if (!_isCurrent(gen)) return;
      await _scheduleReconnect(gen, 'Could not submit WebRTC answer.');
      return;
    }
    await initialCandidatesFuture;
    if (!_isCurrent(gen)) return;

    await _addNewRemoteCandidates(peer, answerResponse.remoteIceCandidates);
    if (!_isCurrent(gen)) return;
    if (answerResponse.iceGatheringState == 'complete') {
      _iceGatheringComplete = true;
    }

    // Do not clobber a 'live' state if ICE/DTLS already connected while the
    // answer HTTP request was still in flight.
    if (_state.phase != CameraLivePhase.live && !_state.hasFirstFrame) {
      _setState(
        _state.copyWith(
          phase: CameraLivePhase.connecting,
          statusLabel: 'Connecting',
          peer: peer,
        ),
      );
    }

    unawaited(
      _pollRemoteCandidates(gen, readyRelay.id, webrtcSession.viewerSessionId),
    );
  }

  Future<CameraRelaySession?> _waitForRelayReady(
    int gen,
    CameraRelaySession initial,
  ) async {
    const fastPollInterval = Duration(milliseconds: 150);
    var current = initial;
    var pollCount = 0;
    final deadline = _now().add(relayReadyTimeout);

    while (_isCurrent(gen)) {
      if (current.playbackState == 'ready' || current.status == 'active') {
        return current;
      }
      if (current.playbackState == 'failed' ||
          current.playbackState == 'closed') {
        await _scheduleReconnect(
          gen,
          current.failureReason ?? 'Live session ended before starting.',
        );
        return null;
      }
      if (!_now().isBefore(deadline)) {
        await _scheduleReconnect(gen, 'Timed out waiting for live video.');
        return null;
      }
      final delay = pollCount < 10 && fastPollInterval < relayPollInterval
          ? fastPollInterval
          : relayPollInterval;
      pollCount++;
      await _wait(delay);
      if (!_isCurrent(gen)) return null;

      try {
        current = await api.getRelaySession(initial.id);
      } on CameraApiException catch (error) {
        if (!_isCurrent(gen)) return null;
        await _scheduleReconnect(gen, error.userMessage);
        return null;
      } on Object {
        if (!_isCurrent(gen)) return null;
        await _scheduleReconnect(gen, 'Lost contact while starting live view.');
        return null;
      }
    }
    return null;
  }

  Future<CameraWebRtcSession?> _createWebRtcViewerWithRetry(
    int gen,
    String relayId,
  ) async {
    for (var attempt = 0; attempt <= maxActivatingRetries; attempt++) {
      if (!_isCurrent(gen)) return null;
      try {
        final session = await api.createWebRtcSession(relayId);
        if (!_isCurrent(gen)) {
          await _closeViewer(relayId, session.viewerSessionId);
          return null;
        }
        _activeViewerId = session.viewerSessionId;
        return session;
      } on CameraApiException catch (error) {
        if (!_isCurrent(gen)) return null;
        if (error.code == 'relay_session_activating' &&
            attempt < maxActivatingRetries) {
          await _wait(activatingRetryDelay);
          continue;
        }
        await _scheduleReconnect(gen, error.userMessage);
        return null;
      } on Object {
        if (!_isCurrent(gen)) return null;
        await _scheduleReconnect(gen, 'Could not start WebRTC viewer.');
        return null;
      }
    }
    return null;
  }

  void _enqueueOutboundCandidate(
    int gen,
    String relayId,
    CameraWebRtcSession session,
    CameraIceCandidate candidate,
  ) {
    _outboundCandidates.add(candidate);
    if (_outboundCandidates.length >= maxIceCandidateBatchSize) {
      unawaited(
        _flushOutboundCandidates(gen, relayId, session.viewerSessionId),
      );
      return;
    }
    _candidateFlushTimer ??= _startTimer(candidateFlushDelay, () {
      _candidateFlushTimer = null;
      unawaited(
        _flushOutboundCandidates(gen, relayId, session.viewerSessionId),
      );
    });
  }

  Future<void> _flushOutboundCandidates(
    int gen,
    String relayId,
    String viewerId,
  ) async {
    _candidateFlushTimer?.cancel();
    _candidateFlushTimer = null;
    if (!_isCurrent(gen) || _outboundCandidates.isEmpty) {
      _outboundCandidates.clear();
      return;
    }
    final batch = List<CameraIceCandidate>.from(_outboundCandidates);
    _outboundCandidates.clear();
    try {
      final session = await api.addWebRtcCandidates(relayId, viewerId, batch);
      if (!_isCurrent(gen) || session == null) return;
      final peer = _activePeer;
      if (peer != null && session.remoteIceCandidates.isNotEmpty) {
        await _addNewRemoteCandidates(peer, session.remoteIceCandidates);
      }
      if (session.iceGatheringState == 'complete') {
        _iceGatheringComplete = true;
      }
    } on Object {
      // Non-fatal; peer connection may still complete via gathered candidates.
    }
  }

  Future<void> _pollRemoteCandidates(
    int gen,
    String relayId,
    String viewerId,
  ) async {
    const fastPollInterval = Duration(milliseconds: 50);
    const mediumPollInterval = Duration(milliseconds: 100);
    var pollCount = 0;
    while (_isCurrent(gen) &&
        !_iceGatheringComplete &&
        _state.phase != CameraLivePhase.live) {
      if (pollCount > 0) {
        final Duration targetDelay;
        if (pollCount <= 10) {
          targetDelay = fastPollInterval;
        } else if (pollCount <= 20) {
          targetDelay = mediumPollInterval;
        } else {
          targetDelay = candidatePollInterval;
        }
        final delay = targetDelay < candidatePollInterval
            ? targetDelay
            : candidatePollInterval;
        await _wait(delay);
        if (!_isCurrent(gen) ||
            _iceGatheringComplete ||
            _state.phase == CameraLivePhase.live) {
          return;
        }
      }
      pollCount++;
      try {
        final session = await api.getWebRtcSession(relayId, viewerId);
        if (!_isCurrent(gen)) return;
        final peer = _activePeer;
        if (peer != null) {
          await _addNewRemoteCandidates(peer, session.remoteIceCandidates);
        }
        if (session.iceGatheringState == 'complete') {
          _iceGatheringComplete = true;
          return;
        }
      } on Object {
        if (!_isCurrent(gen)) return;
      }
    }
  }

  Future<void> _addNewRemoteCandidates(
    CameraWebRtcPeer peer,
    List<CameraIceCandidate> candidates,
  ) async {
    for (final candidate in candidates) {
      if (!_seenRemoteCandidates.add(candidate.candidate)) continue;
      try {
        await peer.addRemoteCandidate(candidate);
      } on Object {
        // Ignore individual invalid/stale trickle candidates.
      }
    }
  }

  void _handlePeerConnectionState(int gen, String connectionState) {
    if (!_isCurrent(gen)) return;
    if (connectionState == 'connected' || connectionState == 'completed') {
      _cancelDisconnectGraceTimer();
      _markLive(gen, firstFrame: false);
    } else if (connectionState == 'disconnected') {
      if (_disconnectGraceTimer != null) return;
      _setState(
        _state.copyWith(
          statusLabel: 'Reconnecting',
          detailMessage: 'Connection unstable. Trying to recover...',
          peer: _activePeer,
        ),
      );
      _disconnectGraceTimer = _startTimer(disconnectGracePeriod, () {
        _disconnectGraceTimer = null;
        if (!_isCurrent(gen)) return;
        unawaited(_scheduleReconnect(gen, 'Live video disconnected.'));
      });
    } else if (connectionState == 'failed' || connectionState == 'closed') {
      _cancelDisconnectGraceTimer();
      unawaited(
        _scheduleReconnect(
          gen,
          connectionState == 'failed'
              ? 'Live video connection failed.'
              : 'Live video connection closed.',
        ),
      );
    }
  }

  void _cancelDisconnectGraceTimer() {
    final timer = _disconnectGraceTimer;
    _disconnectGraceTimer = null;
    if (timer != null) {
      timer.cancel();
      _activeTimers.remove(timer);
    }
  }

  void _markLive(int gen, {required bool firstFrame}) {
    if (!_isCurrent(gen)) return;
    _cancelDisconnectGraceTimer();
    _setState(
      _state.copyWith(
        phase: CameraLivePhase.live,
        statusLabel: 'Live',
        clearDetailMessage: true,
        canRetry: false,
        hasFirstFrame: firstFrame || _state.hasFirstFrame,
        peer: _activePeer,
      ),
    );
    _liveResetTimer ??= _startTimer(liveResetDuration, () {
      _liveResetTimer = null;
      if (_isCurrent(gen) && _state.phase == CameraLivePhase.live) {
        _reconnectAttempt = 0;
      }
    });
  }

  Future<void> _scheduleReconnect(int gen, String reason) async {
    if (!_isCurrent(gen)) return;
    final nextGen = ++_generation;
    _cancelTimers();
    await _teardownCurrentAttempt(reason: 'viewer_reconnecting');
    if (!_isCurrent(nextGen)) return;

    if (_reconnectAttempt >= reconnectDelays.length) {
      registry.release(this);
      _setState(
        CameraLiveState(
          phase: CameraLivePhase.ended,
          statusLabel: 'Ended',
          detailMessage: reason,
          canRetry: true,
        ),
      );
      return;
    }

    final delay = reconnectDelays[_reconnectAttempt];
    _reconnectAttempt++;
    _setState(
      CameraLiveState(
        phase: CameraLivePhase.reconnecting,
        statusLabel: 'Reconnecting',
        detailMessage: reason,
        canRetry: false,
      ),
    );

    await _wait(delay);
    if (!_isCurrent(nextGen)) return;
    await _runAttempt(nextGen);
  }

  Future<void> _teardownCurrentAttempt({required String reason}) async {
    final relayId = _activeRelayId;
    final viewerId = _activeViewerId;
    final peer = _activePeer;
    _activeRelayId = null;
    _activeViewerId = null;
    _activePeer = null;
    _outboundCandidates.clear();
    _seenRemoteCandidates.clear();
    _iceGatheringComplete = false;
    if (_state.hasAudioTrack) {
      _setState(_state.copyWith(hasAudioTrack: false));
    }
    if (peer != null) {
      await peer.setAudioMuted(true);
    }

    if (peer != null) {
      if (identical(_state.peer, peer)) {
        _setState(
          const CameraLiveState(
            phase: CameraLivePhase.idle,
            statusLabel: 'Closing',
          ),
        );
      }
      await peer.dispose();
    }
    await _closeViewer(relayId, viewerId);
    await _closeRelay(relayId, reason);
  }

  Future<void> _closeViewer(String? relayId, String? viewerId) async {
    if (relayId == null ||
        relayId.isEmpty ||
        viewerId == null ||
        viewerId.isEmpty) {
      return;
    }
    await _runCloseWithOneRetry(
      () => api.closeWebRtcSession(relayId, viewerId),
    );
  }

  Future<void> _closeRelay(String? relayId, String reason) async {
    if (relayId == null || relayId.isEmpty) return;
    await _runCloseWithOneRetry(
      () => api.closeRelaySession(relayId, reason: reason),
    );
  }

  Future<void> _runCloseWithOneRetry(Future<void> Function() action) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        await action();
        return;
      } on CameraApiException catch (error) {
        if (error.statusCode == 404 || error.statusCode == 409) return;
        if (attempt == 1) return;
      } on Object {
        if (attempt == 1) return;
      }
    }
  }

  bool _isTerminalOpenError(String code) => const {
    'camera_retired',
    'live_budget_exhausted',
    'forbidden',
    'unauthorized',
  }.contains(code);

  bool _isCurrent(int gen) => !_disposed && _generation == gen;

  Timer _startTimer(Duration delay, VoidCallback action) {
    late final Timer timer;
    timer = Timer(delay, () {
      _activeTimers.remove(timer);
      action();
    });
    _activeTimers.add(timer);
    return timer;
  }

  Future<void> _wait(Duration delay) {
    if (delay <= Duration.zero) return Future.value();
    final completer = Completer<void>();
    _activeWaits.add(completer);
    late final Timer timer;
    timer = Timer(delay, () {
      _activeTimers.remove(timer);
      _activeWaits.remove(completer);
      if (!completer.isCompleted) completer.complete();
    });
    _activeTimers.add(timer);
    return completer.future;
  }

  void _cancelTimers() {
    _candidateFlushTimer?.cancel();
    _candidateFlushTimer = null;
    _disconnectGraceTimer?.cancel();
    _disconnectGraceTimer = null;
    _liveResetTimer?.cancel();
    _liveResetTimer = null;
    for (final timer in _activeTimers.toList()) {
      timer.cancel();
    }
    _activeTimers.clear();
    for (final waiter in _activeWaits.toList()) {
      if (!waiter.isCompleted) waiter.complete();
    }
    _activeWaits.clear();
  }

  void _setState(CameraLiveState next) {
    _state = next;
    if (!_disposed) {
      notifyListeners();
    }
  }
}
