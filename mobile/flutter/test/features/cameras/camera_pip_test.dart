import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/app/router.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/features/cameras/camera_controls.dart';
import 'package:serviceradar_mobile/features/cameras/camera_fullscreen_page.dart';
import 'package:serviceradar_mobile/features/cameras/cameras.dart';
import 'package:serviceradar_mobile/main.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';

const _camId = '00000000-0000-4000-8000-000000000011';
const _relayId = '00000000-0000-4000-8000-000000000111';
const _viewerId = '00000000-0000-4000-8000-000000000211';
final _baseUri = Uri.parse('https://cameras.example.com');
final _fixedNow = DateTime.utc(2026, 6, 15, 14, 30, 0);

final Uint8List _tinyPng = Uint8List.fromList(const <int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
  0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, //
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, //
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, //
  0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41, //
  0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00, //
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, //
  0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, //
  0x42, 0x60, 0x82, //
]);

class _FakeAuth implements ApiAuth {
  @override
  Future<T> run<T>(Future<T> Function(String accessToken) action) =>
      action('synthetic-token');
}

class _FakeDeviceAuth implements DeviceAuthProvider {
  const _FakeDeviceAuth();

  @override
  Future<bool> authenticate({required String reason}) async => true;
}

class _FakeHttpClient implements MobileHttpClient {
  _FakeHttpClient(this._handler);

  final FutureOr<MobileHttpResponse> Function(MobileHttpRequest request)
  _handler;

  @override
  Future<MobileHttpResponse> send(MobileHttpRequest request) async =>
      _handler(request);

  @override
  void close() {}
}

MobileHttpResponse _json(int status, Object body) => MobileHttpResponse(
  statusCode: status,
  headers: const {'content-type': 'application/json'},
  bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(body))),
);

MobileHttpResponse _png(DateTime capturedAt) => MobileHttpResponse(
  statusCode: 200,
  headers: {
    'content-type': 'image/png',
    'x-camera-captured-at': capturedAt.toIso8601String(),
    'x-camera-image-source': 'live_cache',
  },
  bodyBytes: _tinyPng,
);

class _PipFakePeer implements CameraWebRtcPeer, PipVideoSource {
  _PipFakePeer(this._textureId);

  final int _textureId;
  bool disposed = false;
  bool audioMuted = true;
  void Function(String)? onConnectionState;
  void Function()? onFirstFrame;
  void Function()? onAudioTrack;

  @override
  int? get videoTextureId => disposed ? null : _textureId;

  @override
  Future<String> acceptOfferAndCreateAnswer({
    required String offerSdp,
    required List<CameraIceServer> iceServers,
    required void Function(CameraIceCandidate) onLocalCandidate,
    required void Function(String connectionState) onConnectionState,
    required void Function() onFirstFrame,
    required void Function() onAudioTrack,
  }) async {
    this.onConnectionState = onConnectionState;
    this.onFirstFrame = onFirstFrame;
    this.onAudioTrack = onAudioTrack;
    return 'v=0\r\ns=synthetic-answer\r\n';
  }

  @override
  Future<void> addRemoteCandidate(CameraIceCandidate candidate) async {}

  @override
  Future<void> setAudioMuted(bool muted) async {
    audioMuted = muted;
  }

  @override
  Widget buildVideoView({BoxFit fit = BoxFit.contain}) =>
      const ColoredBox(key: ValueKey('pip_fake_webrtc'), color: Colors.black);

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

class _PipFakePeerFactory implements CameraWebRtcPeerFactory {
  final List<_PipFakePeer> created = [];
  int _nextTextureId = 41;

  @override
  Future<CameraWebRtcPeer> create() async {
    final peer = _PipFakePeer(_nextTextureId++);
    created.add(peer);
    return peer;
  }
}

class _PipFakeHlsPlayer implements CameraHlsPlayer {
  _PipFakeHlsPlayer(this.uri);

  final Uri uri;
  bool initialized = false;
  bool playing = false;
  bool disposed = false;
  Duration currentPosition = const Duration(seconds: 15);
  Duration totalDuration = const Duration(minutes: 5);
  final List<Duration> seeks = [];
  final List<Duration> seekRequests = [];
  int pauseCount = 0;
  int playCount = 0;
  Completer<void>? initGate;
  Completer<void>? seekGate;
  bool reportsInitializedBeforeReady = false;
  bool ticketExpired = false;
  bool seekExpiresTicket = false;

  @override
  VoidCallback? onStateChanged;

  @override
  Future<void> initialize() async {
    if (reportsInitializedBeforeReady) initialized = true;
    await initGate?.future;
    if (ticketExpired) throw StateError('expired ticket');
    initialized = true;
    onStateChanged?.call();
  }

  @override
  Future<void> play() async {
    playing = true;
    playCount++;
    onStateChanged?.call();
  }

  @override
  Future<void> pause() async {
    playing = false;
    pauseCount++;
    onStateChanged?.call();
  }

  @override
  Future<void> seekTo(Duration position) async {
    seekRequests.add(position);
    if (seekExpiresTicket) {
      ticketExpired = true;
      onStateChanged?.call();
      return;
    }
    await seekGate?.future;
    currentPosition = position;
    seeks.add(position);
    onStateChanged?.call();
  }

  @override
  Duration get position => currentPosition;

  @override
  Duration get duration => totalDuration;

  @override
  bool get isPlaying => playing;

  @override
  bool get isInitialized => initialized;

  @override
  bool get hasError => ticketExpired;

  @override
  bool get isAuthError => ticketExpired;

  @override
  double? get aspectRatio => 16 / 9;

  @override
  String? get errorDescription => null;

  @override
  Widget buildView({BoxFit fit = BoxFit.contain}) =>
      const ColoredBox(key: ValueKey('pip_fake_hls'), color: Colors.blueGrey);

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

class _PipFakeHlsFactory implements CameraHlsPlayerFactory {
  final List<_PipFakeHlsPlayer> created = [];
  bool holdInitialization = false;
  bool reportInitializedBeforeReady = false;

  @override
  CameraHlsPlayer create(Uri playlistUri) {
    final player = _PipFakeHlsPlayer(playlistUri)
      ..initGate = holdInitialization ? Completer<void>() : null
      ..reportsInitializedBeforeReady = reportInitializedBeforeReady;
    created.add(player);
    return player;
  }
}

class _RecordingHarness {
  _RecordingHarness._();

  final peerFactory = _PipFakePeerFactory();
  final hlsFactory = _PipFakeHlsFactory();
  final calls = <MethodCall>[];
  final playbackBodies = <Map<String, Object?>>[];
  final pipController = CameraPipController();
  var playbackRequests = 0;
  var relayOpens = 0;
  var rejectPlayback = false;
  Completer<void>? playbackGate;
  List<Map<String, Object?>>? clips;
  String? nativePlaylistUrl;
  Duration? overlayDetectionOffset;
  bool emptyTimeline = false;

  /// Emits a native PiP event the way the iOS plugin does: HLS playback
  /// events describe the native item, i.e. the playlist last sent to it.
  Future<void> emitNativeEvent(
    WidgetTester tester,
    Map<String, Object?> payload,
  ) {
    final url = nativePlaylistUrl;
    final describesItem = payload['event'] != 'active';
    return _emitNativePipEvent(tester, {
      if (describesItem && url != null) 'playlistUrl': url,
      ...payload,
    });
  }

  static Future<_RecordingHarness> mount(
    WidgetTester tester, {
    required TargetPlatform platform,
    bool Function()? isAppLocked,
    Future<void> Function()? waitUntilUnlocked,
    List<Map<String, Object?>>? clips,
    Duration? overlayDetectionOffset,
    CameraSemanticSearchHit? initialSearchHit,
    bool emptyTimeline = false,
  }) async {
    final h = _RecordingHarness._()
      ..clips = clips
      ..overlayDetectionOffset = overlayDetectionOffset
      ..emptyTimeline = emptyTimeline;
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    const channel = MethodChannel(MethodChannelCameraPipBridge.channelName);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      h.calls.add(call);
      final args = call.arguments;
      if (call.method == 'enterPiP' && args is Map) {
        h.nativePlaylistUrl = args['playlistUrl'] as String?;
      } else if (call.method == 'updatePiPState' &&
          args is Map &&
          args['playlistUrl'] is String) {
        h.nativePlaylistUrl = args['playlistUrl'] as String;
      }
      if (call.method == 'isSupported') return true;
      if (call.method == 'enterPiP') return true;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final httpClient = _FakeHttpClient(h._respond);
    final api = CameraApi(
      api: ServiceRadarApi(httpClient: httpClient, now: () => _fixedNow),
      httpClient: httpClient,
      baseUri: _baseUri,
      auth: _FakeAuth(),
      now: () => _fixedNow,
    );
    final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
    addTearDown(queue.dispose);
    addTearDown(h.pipController.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildShiftTheme(Brightness.light, platform),
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(390, 844),
            disableAnimations: true,
          ),
          child: CameraDetailScreen(
            camera: _makeCamera(),
            api: api,
            snapshotQueue: queue,
            baseUri: _baseUri,
            bootstrap: _makeBootstrap(),
            liveRegistry: CameraLiveSessionRegistry(),
            peerFactory: h.peerFactory,
            hlsPlayerFactory: h.hlsFactory,
            pipController: h.pipController,
            isMeteredNetwork: () => false,
            now: _fixedNow,
            isAppLocked: isAppLocked,
            waitUntilUnlocked: waitUntilUnlocked,
            initialSearchHit: initialSearchHit,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    await tester.tap(
      find.byKey(const ValueKey('camera_recordings_tab_timeline')),
    );
    await tester.pump();
    return h;
  }

  FutureOr<MobileHttpResponse> _respond(MobileHttpRequest req) {
    final path = req.uri.path;
    if (path == '/api/cameras/$_camId/snapshot' ||
        path.startsWith('/api/cameras/$_camId/timeline/thumbnails/')) {
      return _png(_fixedNow);
    }
    if (path == '/api/camera-relay-sessions' && req.method == 'POST') {
      relayOpens++;
      return _json(200, {
        'data': {
          'id': _relayId,
          'camera_source_id': _camId,
          'status': 'active',
          'playback_state': 'ready',
          'webrtc_enabled': true,
          'ice_servers': [],
        },
      });
    }
    if (path == '/api/camera-relay-sessions/$_relayId/webrtc/session' &&
        req.method == 'POST') {
      return _json(200, {
        'data': {
          'relay_session_id': _relayId,
          'viewer_session_id': _viewerId,
          'offer_sdp': 'v=0\r\ns=synthetic-offer\r\n',
          'ice_servers': [],
          'remote_ice_candidates': [],
          'ice_gathering_state': 'complete',
        },
      });
    }
    if (path.endsWith('/answer')) {
      return _json(200, {
        'data': {
          'relay_session_id': _relayId,
          'viewer_session_id': _viewerId,
          'remote_ice_candidates': [],
          'ice_gathering_state': 'complete',
        },
      });
    }
    if (path == '/api/cameras/$_camId/timeline') {
      final blockStart = _fixedNow.subtract(const Duration(minutes: 15));
      final blockEnd = _fixedNow.subtract(const Duration(minutes: 5));
      return _json(200, {
        'data': {
          'camera_source_id': _camId,
          'from_us': _fixedNow
              .subtract(const Duration(hours: 2))
              .microsecondsSinceEpoch,
          'to_us': _fixedNow.microsecondsSinceEpoch,
          'blocks': [
            if (!emptyTimeline)
              {
                'id': 'blk-1',
                'recording_block_id': 'rb-1',
                'camera_source_id': _camId,
                'timeline_start_us': blockStart.microsecondsSinceEpoch,
                'timeline_end_us': blockEnd.microsecondsSinceEpoch,
                'playable?': true,
              },
          ],
          'gaps': [],
          'buckets': [],
        },
      });
    }
    final detectionOffset = overlayDetectionOffset;
    if (detectionOffset != null &&
        path == '/api/cameras/$_camId/timeline/overlays') {
      final fromUs = int.parse(req.uri.queryParameters['from_us']!);
      return _json(200, {
        'data': {
          'vantage_available': true,
          'detections': [
            {
              'visual_frame_id': 'frame-synthetic-overlay',
              'timeline_ts_us': fromUs + detectionOffset.inMicroseconds,
              'bbox': [0.1, 0.1, 0.4, 0.6],
              'object_class': 'vehicle',
              'score': 0.9,
            },
          ],
        },
      });
    }
    final clipList = clips;
    if (clipList != null && path == '/api/cameras/$_camId/timeline/clips') {
      return _json(200, {
        'data': {
          'camera_source_id': _camId,
          'from_us': _fixedNow
              .subtract(const Duration(hours: 2))
              .microsecondsSinceEpoch,
          'to_us': _fixedNow.microsecondsSinceEpoch,
          'total_count': clipList.length,
          'counts': {
            'all': clipList.length,
            'smart': clipList.length,
            'basic': 0,
          },
          'clips': clipList,
        },
      });
    }
    if (path == '/api/mobile/v1/cameras/$_camId/playback') {
      playbackRequests++;
      final body = jsonDecode(utf8.decode(req.body!)) as Map<String, Object?>;
      playbackBodies.add(body);
      final gate = playbackGate;
      if (rejectPlayback) {
        final rejected = _json(403, {'error': 'forbidden'});
        return gate == null ? rejected : gate.future.then((_) => rejected);
      }
      final response = _json(200, {
        'data': {
          'playlist_path':
              '/api/mobile/v1/hls/synthetic-ticket-$playbackRequests/index.m3u8',
          'expires_at': _fixedNow
              .add(const Duration(minutes: 10))
              .toIso8601String(),
          'from_us': body['from_us'],
          'to_us': body['to_us'],
        },
      });
      return gate == null ? response : gate.future.then((_) => response);
    }
    return _json(200, {'ok': true});
  }
}

void _dispatchBackgroundLifecycle(WidgetTester tester) {
  for (final state in const [
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
  ]) {
    tester.binding.handleAppLifecycleStateChanged(state);
  }
}

void _dispatchForegroundLifecycle(WidgetTester tester) {
  for (final state in const [
    AppLifecycleState.hidden,
    AppLifecycleState.inactive,
    AppLifecycleState.resumed,
  ]) {
    tester.binding.handleAppLifecycleStateChanged(state);
  }
}

final Finder _stageSnapshot = find.byWidgetPredicate(
  (w) =>
      w is Image &&
      find
          .ancestor(
            of: find.byWidget(w),
            matching: find.byType(CameraBlockThumbnail),
          )
          .evaluate()
          .isEmpty,
);

Future<void> _emitNativePipEvent(
  WidgetTester tester,
  Map<String, Object?> payload,
) async {
  const codec = StandardMethodCodec();
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(
        MethodChannelCameraPipBridge.channelName,
        codec.encodeMethodCall(MethodCall('onPipEvent', payload)),
        (_) {},
      );
  await tester.pump();
}

Future<InMemoryKeyValueStore> _seededStore({int? lockTimeoutSeconds}) async {
  final store = InMemoryKeyValueStore();
  final installationStore = InstallationStore(store);
  final record = await installationStore.upsertInstallation(
    id: 'inst-synthetic-pip',
    serverAddress: 'https://cameras.example.com',
    displayName: 'cameras.example.com',
  );
  await installationStore.setActiveInstallationId(record.id);
  await installationStore.saveTokens(
    record.id,
    const StoredTokens(accessToken: 'synthetic-access-token'),
  );
  await installationStore.saveLockTimeoutSeconds(lockTimeoutSeconds);
  return store;
}

CameraSource _makeCamera() => CameraSource.fromJson({
  'id': _camId,
  'display_name': 'North gate',
  'availability_status': 'available',
  'vendor': 'ExampleCam',
  'site': 'North campus',
  'stream_profiles': [
    {'id': 'prof-main', 'profile_name': 'main'},
  ],
});

BootstrapInfo _makeBootstrap() => const BootstrapInfo(
  apiLevel: 1,
  user: MobileUser(
    id: 'user-synthetic-1',
    displayName: 'Example Operator',
    email: 'operator@example.com',
    role: 'admin',
  ),
  permissions: {'cameras.view'},
  features: {
    'cameras': FeatureStatus(
      id: MobileFeatureId.cameras,
      rawId: 'cameras',
      available: true,
    ),
    'camera_live_view': FeatureStatus(
      id: MobileFeatureId.cameraLiveView,
      rawId: 'camera_live_view',
      available: true,
    ),
  },
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('CameraPipController & platform channel bridge', () {
    testWidgets(
      'queries support, sends WebRTC/HLS enterPiP payloads, and tracks active/restored/stopped events',
      (tester) async {
        final calls = <MethodCall>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              const MethodChannel(MethodChannelCameraPipBridge.channelName),
              (call) async {
                calls.add(call);
                if (call.method == 'isSupported') return true;
                if (call.method == 'enterPiP') return true;
                return null;
              },
            );
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(
                const MethodChannel(MethodChannelCameraPipBridge.channelName),
                null,
              );
        });

        final controller = CameraPipController();
        addTearDown(controller.dispose);
        final events = <CameraPipEvent>[];
        controller.addEventListener(events.add);

        expect(await controller.checkSupport(), isTrue);
        expect(controller.isSupported, isTrue);

        const liveContext = CameraPipPlaybackContext(
          mode: CameraPipMode.webrtc,
          textureId: 42,
        );
        expect(await controller.enterPiP(liveContext), isTrue);
        expect(controller.phase, CameraPipPhase.entering);
        expect(calls.last.method, 'enterPiP');
        expect((calls.last.arguments as Map)['mode'], 'webrtc');
        expect((calls.last.arguments as Map)['textureId'], 42);

        await _emitNativePipEvent(tester, {
          'event': 'active',
          'inPipWindow': true,
        });
        expect(controller.isPipActive, isTrue);
        expect(controller.isInPipWindow, isTrue);

        await _emitNativePipEvent(tester, {'event': 'restored'});
        expect(controller.isPipActive, isFalse);
        expect(controller.isInPipWindow, isFalse);
        expect(events.last.type, CameraPipEventType.restored);

        final hlsContext = CameraPipPlaybackContext(
          mode: CameraPipMode.hls,
          playlistUri: Uri.parse(
            'https://cameras.example.com/api/mobile/v1/hls/t1/index.m3u8',
          ),
          position: const Duration(seconds: 32),
          isPlaying: true,
        );
        expect(await controller.enterPiP(hlsContext), isTrue);
        expect((calls.last.arguments as Map)['mode'], 'hls');
        expect((calls.last.arguments as Map)['positionMs'], 32000);
        expect((calls.last.arguments as Map)['isPlaying'], isTrue);

        await _emitNativePipEvent(tester, {
          'event': 'stopped',
          'positionMs': 48000,
          'isPlaying': false,
        });
        expect(controller.isPipActive, isFalse);
        expect(events.last.type, CameraPipEventType.stopped);
        expect(events.last.position, const Duration(seconds: 48));
        expect(events.last.isPlaying, isFalse);
      },
    );

    test('a second enterPiP while the first is still entering is rejected without touching the native request', () async {
      final pending = Completer<bool>();
      var enterCalls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel(MethodChannelCameraPipBridge.channelName),
            (call) async {
              if (call.method == 'enterPiP') {
                enterCalls++;
                return pending.future;
              }
              return null;
            },
          );
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              const MethodChannel(MethodChannelCameraPipBridge.channelName),
              null,
            );
      });
      final controller = CameraPipController();
      addTearDown(controller.dispose);
      const ctx = CameraPipPlaybackContext(
        mode: CameraPipMode.webrtc,
        textureId: 7,
      );

      final first = controller.enterPiP(ctx);
      expect(await controller.enterPiP(ctx), isFalse);
      expect(controller.phase, CameraPipPhase.entering);
      pending.complete(true);
      expect(await first, isTrue);
      expect(enterCalls, 1);
      expect(controller.phase, CameraPipPhase.entering);
    });

    test('AppLockController keeps active PiP unlocked and applies the lock timeout when PiP exits', () async {
      final clock = FakeClock(DateTime.utc(2026, 6, 15, 12, 0));
      final lock = AppLockController(
        authProvider: const _FakeDeviceAuth(),
        clock: clock,
        initialTimeoutSeconds: 0,
      );

      // Active PiP away from the app never locks by itself, even with an
      // immediate (0s) timeout.
      lock.setPipActive(true);
      lock.onBackground();
      clock.advance(const Duration(minutes: 10));
      expect(lock.isLocked, isFalse);

      // Restoring the floating player into the app locks it.
      lock.setPipActive(false, isAppInBackground: false);
      expect(lock.isLocked, isTrue);
      expect(await lock.unlock(), isTrue);

      // Returning to the app while PiP keeps playing locks the app UI
      // without ending PiP.
      lock.setPipActive(true);
      lock.onBackground();
      expect(lock.onForeground(), isTrue);
      expect(lock.isPipActive, isTrue);
      expect(await lock.unlock(), isTrue);
      lock.setPipActive(false, isAppInBackground: false);
      expect(lock.isLocked, isFalse);

      // Closing PiP in background with timeout == 0 locks immediately.
      lock.setPipActive(true);
      lock.onBackground();
      lock.setPipActive(false, isAppInBackground: true);
      expect(lock.isLocked, isTrue);

      // With a 60s timeout, time spent away in PiP counts toward it.
      final timedLock = AppLockController(
        authProvider: const _FakeDeviceAuth(),
        clock: clock,
        initialTimeoutSeconds: 60,
      );
      timedLock.setPipActive(true);
      timedLock.onBackground();
      clock.advance(const Duration(seconds: 30));
      timedLock.setPipActive(false, isAppInBackground: false);
      expect(timedLock.isLocked, isFalse);

      timedLock.setPipActive(true);
      timedLock.onBackground();
      clock.advance(const Duration(seconds: 61));
      timedLock.setPipActive(false, isAppInBackground: false);
      expect(timedLock.isLocked, isTrue);
      expect(await timedLock.unlock(), isTrue);

      // Dismissing PiP while backgrounded keeps the timer running from
      // when the app was left, not from the dismissal.
      timedLock.setPipActive(true);
      timedLock.onBackground();
      clock.advance(const Duration(seconds: 50));
      timedLock.setPipActive(false, isAppInBackground: true);
      expect(timedLock.isLocked, isFalse);
      clock.advance(const Duration(seconds: 11));
      expect(timedLock.onForeground(), isTrue);
    });
  });

  for (final failRenewedOverlays in [false, true]) {
    test(
      'a renewed playback ticket restores a semantic hit\'s seeded detection when the renewed window overlay request ${failRenewedOverlays ? 'fails' : 'is empty'}',
      () async {
        final blockStart = _fixedNow.subtract(const Duration(minutes: 15));
        final blockEnd = _fixedNow.subtract(const Duration(minutes: 5));
        final clipStart = blockStart.add(const Duration(minutes: 1));
        var playbackRequests = 0;
        var overlayRequests = 0;
        final httpClient = _FakeHttpClient((req) {
          final path = req.uri.path;
          if (path == '/api/cameras/$_camId/timeline') {
            return _json(200, {
              'data': {
                'camera_source_id': _camId,
                'from_us': _fixedNow
                    .subtract(const Duration(hours: 2))
                    .microsecondsSinceEpoch,
                'to_us': _fixedNow.microsecondsSinceEpoch,
                'blocks': [
                  {
                    'id': 'blk-1',
                    'camera_source_id': _camId,
                    'timeline_start_us': blockStart.microsecondsSinceEpoch,
                    'timeline_end_us': blockEnd.microsecondsSinceEpoch,
                    'playable?': true,
                  },
                ],
                'gaps': [],
                'buckets': [],
              },
            });
          }
          if (path == '/api/cameras/$_camId/timeline/overlays') {
            overlayRequests++;
            if (failRenewedOverlays && overlayRequests == 2) {
              return _json(500, {'error': 'unavailable'});
            }
            final fromUs = int.parse(req.uri.queryParameters['from_us']!);
            return _json(200, {
              'data': {
                'vantage_available': true,
                'detections': [
                  if (overlayRequests == 1)
                    {
                      'visual_frame_id': 'frame-synthetic-server',
                      'timeline_ts_us':
                          fromUs + const Duration(minutes: 4).inMicroseconds,
                      'bbox': [0.1, 0.1, 0.4, 0.6],
                      'object_class': 'vehicle',
                      'score': 0.9,
                    },
                ],
              },
            });
          }
          if (path == '/api/mobile/v1/cameras/$_camId/playback') {
            playbackRequests++;
            final body =
                jsonDecode(utf8.decode(req.body!)) as Map<String, Object?>;
            return _json(200, {
              'data': {
                'playlist_path':
                    '/api/mobile/v1/hls/synthetic-ticket-$playbackRequests/index.m3u8',
                'expires_at': _fixedNow
                    .add(const Duration(minutes: 10))
                    .toIso8601String(),
                'from_us': body['from_us'],
                'to_us': body['to_us'],
              },
            });
          }
          return _json(404, {'error': 'not_found'});
        });
        final controller = CameraRecordingsController(
          api: CameraApi(
            api: ServiceRadarApi(httpClient: httpClient, now: () => _fixedNow),
            httpClient: httpClient,
            baseUri: _baseUri,
            auth: _FakeAuth(),
            now: () => _fixedNow,
          ),
          cameraSourceId: _camId,
          baseUri: _baseUri,
          initialDay: _fixedNow,
        );
        addTearDown(controller.dispose);
        await controller.loadDay(_fixedNow);

        final hit = CameraSemanticSearchHit(
          cameraSourceId: _camId,
          cameraDisplayName: 'North gate',
          visualFrameId: 'frame-synthetic-seed',
          clipStartUs: clipStart.microsecondsSinceEpoch,
          clipEndUs: clipStart
              .add(const Duration(seconds: 6))
              .microsecondsSinceEpoch,
          bestTimelineTsUs: clipStart
              .add(const Duration(seconds: 1))
              .microsecondsSinceEpoch,
          score: 0.9,
          objectClass: 'person',
          bbox: const CameraBbox(x1: 0.1, y1: 0.2, x2: 0.4, y2: 0.8),
        );
        final first = await controller.playSemanticHit(hit);
        await Future<void>.delayed(Duration.zero);
        expect(first, isNotNull);
        expect(controller.state.overlayDetections.map((d) => d.visualFrameId), [
          'frame-synthetic-server',
        ]);

        final renewed = await controller.renewExpiredTicket(clipStart);
        await Future<void>.delayed(Duration.zero);
        expect(renewed, isNotNull);
        expect(overlayRequests, 2);
        expect(controller.state.overlayDetections.map((d) => d.visualFrameId), [
          'frame-synthetic-seed',
        ]);
      },
    );
  }

  test('a renewed playback ticket loads detection overlays for the renewed window interval', () async {
    final blockStart = _fixedNow.subtract(const Duration(minutes: 15));
    final blockEnd = _fixedNow.subtract(const Duration(minutes: 5));
    final overlayFromUs = <int>[];
    var playbackRequests = 0;
    final httpClient = _FakeHttpClient((req) {
      final path = req.uri.path;
      if (path == '/api/cameras/$_camId/timeline') {
        return _json(200, {
          'data': {
            'camera_source_id': _camId,
            'from_us': _fixedNow
                .subtract(const Duration(hours: 2))
                .microsecondsSinceEpoch,
            'to_us': _fixedNow.microsecondsSinceEpoch,
            'blocks': [
              {
                'id': 'blk-1',
                'camera_source_id': _camId,
                'timeline_start_us': blockStart.microsecondsSinceEpoch,
                'timeline_end_us': blockEnd.microsecondsSinceEpoch,
                'playable?': true,
              },
            ],
            'gaps': [],
            'buckets': [],
          },
        });
      }
      if (path == '/api/cameras/$_camId/timeline/overlays') {
        final fromUs = int.parse(req.uri.queryParameters['from_us']!);
        overlayFromUs.add(fromUs);
        return _json(200, {
          'data': {
            'vantage_available': true,
            'detections': [
              {
                'visual_frame_id': 'frame-synthetic-${overlayFromUs.length}',
                'timeline_ts_us':
                    fromUs + const Duration(minutes: 7).inMicroseconds,
                'bbox': [0.1, 0.1, 0.4, 0.6],
                'object_class': 'vehicle',
                'score': 0.9,
              },
            ],
          },
        });
      }
      if (path == '/api/mobile/v1/cameras/$_camId/playback') {
        playbackRequests++;
        final body = jsonDecode(utf8.decode(req.body!)) as Map<String, Object?>;
        return _json(200, {
          'data': {
            'playlist_path':
                '/api/mobile/v1/hls/synthetic-ticket-$playbackRequests/index.m3u8',
            'expires_at': _fixedNow
                .add(const Duration(minutes: 10))
                .toIso8601String(),
            'from_us': body['from_us'],
            'to_us': body['to_us'],
          },
        });
      }
      return _json(404, {'error': 'not_found'});
    });
    final controller = CameraRecordingsController(
      api: CameraApi(
        api: ServiceRadarApi(httpClient: httpClient, now: () => _fixedNow),
        httpClient: httpClient,
        baseUri: _baseUri,
        auth: _FakeAuth(),
        now: () => _fixedNow,
      ),
      cameraSourceId: _camId,
      baseUri: _baseUri,
      initialDay: _fixedNow,
    );
    addTearDown(controller.dispose);
    await controller.loadDay(_fixedNow);

    final first = await controller.playFrom(blockStart);
    await Future<void>.delayed(Duration.zero);
    expect(first, isNotNull);
    expect(overlayFromUs, [first!.fromUs]);

    // Renewing five minutes in moves the window to the resume point; its
    // detections come from the renewed interval.
    final resumeAt = blockStart.add(const Duration(minutes: 5));
    final renewed = await controller.renewExpiredTicket(resumeAt);
    await Future<void>.delayed(Duration.zero);
    expect(renewed, isNotNull);
    expect(renewed!.fromUs, resumeAt.microsecondsSinceEpoch);
    expect(overlayFromUs, [first.fromUs, renewed.fromUs]);
    final matched = controller.activeOverlaysAt(const Duration(minutes: 7));
    expect(matched, hasLength(1));
    expect(matched.single.visualFrameId, 'frame-synthetic-2');
  });

  group('CameraDetailScreen + AppLockGate PiP integration', () {
    testWidgets(
      'the production camera route keeps its screen through App Lock and unlock, an account switch replaces it, and sign-out disposes it',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final calls = <MethodCall>[];
        const channel = MethodChannel(MethodChannelCameraPipBridge.channelName);
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          if (call.method == 'isSupported') return true;
          return null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

        final httpClient = _FakeHttpClient((req) {
          if (req.uri.path == '/api/mobile/v1/bootstrap') {
            return _json(200, {
              'api_level': 1,
              'user': {
                'id': 'user-synthetic-1',
                'display_name': 'Example Operator',
                'email': 'operator@example.com',
                'role': 'admin',
              },
              'permissions': ['cameras.view'],
              'features': [
                {'id': 'cameras', 'available': true},
                {'id': 'camera_live_view', 'available': false},
              ],
            });
          }
          if (req.uri.path == '/api/query') {
            return _json(200, {
              'results': [
                {
                  'id': _camId,
                  'display_name': 'South dock',
                  'availability_status': 'available',
                  'vendor': 'ExampleCam',
                  'site': 'South campus',
                  'stream_profiles': [],
                },
              ],
              'pagination': {},
            });
          }
          return _json(404, {'error': 'not_found'});
        });
        final store = await _seededStore(lockTimeoutSeconds: 0);
        final clock = FakeClock(_fixedNow);
        final container = ProviderContainer(
          overrides: [
            secureKeyValueStoreProvider.overrideWithValue(store),
            mobileHttpClientProvider.overrideWithValue(httpClient),
            deviceAuthProvider.overrideWithValue(const _FakeDeviceAuth()),
            clockProvider.overrideWithValue(clock),
          ],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: const ServiceRadarRouterView(),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey<String>('app_lock_unlock_button')),
        );
        await tester.pumpAndSettle();

        final clipStart = _fixedNow.subtract(const Duration(minutes: 10));
        final hit = CameraSemanticSearchHit(
          cameraSourceId: _camId,
          cameraDisplayName: 'North gate',
          visualFrameId: 'frame-synthetic-previous-account',
          clipStartUs: clipStart.microsecondsSinceEpoch,
          clipEndUs: clipStart
              .add(const Duration(seconds: 6))
              .microsecondsSinceEpoch,
          bestTimelineTsUs: clipStart
              .add(const Duration(seconds: 1))
              .microsecondsSinceEpoch,
          score: 0.9,
          objectClass: 'person',
          bbox: const CameraBbox(x1: 0.1, y1: 0.2, x2: 0.4, y2: 0.8),
        );
        unawaited(
          container
              .read(appRouterProvider)
              .push(
                '/cameras/$_camId',
                extra: CameraDetailRouteArgs(
                  camera: _makeCamera(),
                  initialSearchHit: hit,
                ),
              ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final screen = find.byType(CameraDetailScreen, skipOffstage: false);
        final original = tester.state<State<CameraDetailScreen>>(screen);
        expect(original.widget.initialSearchHit, same(hit));
        expect(find.text('North gate', skipOffstage: false), findsWidgets);
        final originalApi = container.read(cameraApiProvider);
        final originalQueue = container.read(cameraSnapshotQueueProvider);
        expect(originalApi, isNotNull);
        expect(originalQueue, isNotNull);

        container.read(appLockStateProvider.notifier).lock();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(
          find.byKey(const ValueKey<String>('app_lock_screen')),
          findsOneWidget,
        );
        expect(original.mounted, isTrue);
        expect(tester.state(screen), same(original));

        await tester.tap(
          find.byKey(const ValueKey<String>('app_lock_unlock_button')),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(original.mounted, isTrue);
        expect(tester.state(screen), same(original));
        expect(original.widget.initialSearchHit, same(hit));
        expect(calls.where((c) => c.method == 'exitPiP'), isEmpty);
        expect(container.read(cameraApiProvider), same(originalApi));
        expect(
          container.read(cameraSnapshotQueueProvider),
          same(originalQueue),
        );

        await InstallationStore(store)
            .rotateFleetCacheScope('inst-synthetic-pip');
        container.invalidate(activeApiSessionProvider);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final switchedApi = container.read(cameraApiProvider);
        expect(switchedApi, isNotNull);
        expect(switchedApi, isNot(same(originalApi)));
        expect(
          container.read(cameraSnapshotQueueProvider),
          isNot(same(originalQueue)),
        );
        expect(original.mounted, isFalse);
        await tester.pump(const Duration(milliseconds: 50));
        final loader = tester.widget<CameraDetailRouteLoader>(
          find.byType(CameraDetailRouteLoader, skipOffstage: false),
        );
        expect(loader.initialSearchHit, isNull);
        final switched = tester.state<State<CameraDetailScreen>>(screen);
        expect(switched, isNot(same(original)));
        expect(switched.widget.camera.displayName, 'South dock');
        expect(switched.widget.initialSearchHit, isNull);
        expect(find.text('North gate', skipOffstage: false), findsNothing);

        container.read(signOutGenerationProvider.notifier).bump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(switched.mounted, isFalse);
      },
    );

    testWidgets(
      'dismissing Android PiP before the app reports background keeps the App Lock timer running from when the app was left',
      (tester) async {
        final httpClient = _FakeHttpClient((req) {
          final path = req.uri.path;
          if (path == '/.well-known/serviceradar/mobile') {
            return _json(200, {
              'product': 'serviceradar',
              'api_level': 1,
              'oauth': {
                'authorization_path': '/oauth/authorize',
                'token_path': '/oauth/token',
                'revocation_path': '/oauth/revoke',
                'client_id': 'serviceradar-mobile',
                'redirect_uri': 'com.serviceradar.mobile:/oauth/callback',
                'scope': 'mobile',
              },
              'sign_in': {'available': true},
            });
          }
          if (path == '/api/mobile/v1/bootstrap') {
            return _json(200, {
              'api_level': 1,
              'user': {
                'id': 'user-synthetic-1',
                'display_name': 'Example Operator',
                'email': 'operator@example.com',
                'role': 'admin',
              },
              'permissions': ['cameras.view'],
              'features': [
                {'id': 'cameras', 'available': true},
              ],
            });
          }
          if (path == '/api/query') {
            return _json(200, {'results': [], 'pagination': {}});
          }
          return _json(404, {'error': 'not_found'});
        });
        final store = await _seededStore(lockTimeoutSeconds: 60);
        final clock = FakeClock(_fixedNow);
        final container = ProviderContainer(
          overrides: [
            secureKeyValueStoreProvider.overrideWithValue(store),
            mobileHttpClientProvider.overrideWithValue(httpClient),
            deviceAuthProvider.overrideWithValue(const _FakeDeviceAuth()),
            clockProvider.overrideWithValue(clock),
          ],
        );
        addTearDown(container.dispose);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: const ServiceRadarRouterView(),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey<String>('app_lock_unlock_button')),
        );
        await tester.pumpAndSettle();
        expect(container.read(appLockControllerProvider).isLocked, isFalse);

        // The activity shrinks into the PiP window and stays inactive.
        await _emitNativePipEvent(tester, {
          'event': 'active',
          'inPipWindow': true,
        });
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        await tester.pump();

        // 50s later the PiP window is dismissed before Flutter reports the
        // app as hidden or paused.
        clock.advance(const Duration(seconds: 50));
        await _emitNativePipEvent(tester, {'event': 'stopped'});
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        expect(container.read(appLockControllerProvider).isLocked, isFalse);

        // Reopening 11s later is 61s away from the app: past the timeout.
        clock.advance(const Duration(seconds: 11));
        _dispatchForegroundLifecycle(tester);
        await tester.pumpAndSettle();
        expect(container.read(appLockControllerProvider).isLocked, isTrue);
        expect(
          find.byKey(const ValueKey<String>('app_lock_screen')),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'active Android PiP suppresses AppLockScreen, keeps WebRTC alive in background, and tears down cleanly when PiP stops in background',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        var closeRelayCalls = 0;
        var closeViewerCalls = 0;
        final peerFactory = _PipFakePeerFactory();
        final hlsFactory = _PipFakeHlsFactory();
        final calls = <MethodCall>[];

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              const MethodChannel(MethodChannelCameraPipBridge.channelName),
              (call) async {
                calls.add(call);
                if (call.method == 'isSupported') return true;
                if (call.method == 'enterPiP') return true;
                return null;
              },
            );
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(
                const MethodChannel(MethodChannelCameraPipBridge.channelName),
                null,
              );
        });

        final httpClient = _FakeHttpClient((req) {
          final path = req.uri.path;
          if (path == '/.well-known/serviceradar/mobile') {
            return _json(200, {
              'product': 'serviceradar',
              'api_level': 1,
              'oauth': {
                'authorization_path': '/oauth/authorize',
                'token_path': '/oauth/token',
                'revocation_path': '/oauth/revoke',
                'client_id': 'serviceradar-mobile',
                'redirect_uri': 'com.serviceradar.mobile:/oauth/callback',
                'scope': 'mobile',
              },
              'sign_in': {'available': true},
            });
          }
          if (path == '/api/mobile/v1/bootstrap') {
            return _json(200, {
              'api_level': 1,
              'user': {
                'id': 'user-synthetic-1',
                'display_name': 'Example Operator',
                'email': 'operator@example.com',
                'role': 'admin',
              },
              'permissions': ['cameras.view'],
              'features': [
                {'id': 'cameras', 'available': true},
                {'id': 'camera_live_view', 'available': true},
              ],
            });
          }
          if (path == '/api/query') {
            return _json(200, {'results': [], 'pagination': {}});
          }
          if (path == '/api/cameras/$_camId/snapshot' ||
              path.startsWith('/api/cameras/$_camId/timeline/thumbnails/')) {
            return _png(_fixedNow);
          }
          if (path == '/api/camera-relay-sessions' && req.method == 'POST') {
            return _json(200, {
              'data': {
                'id': _relayId,
                'camera_source_id': _camId,
                'status': 'active',
                'playback_state': 'ready',
                'webrtc_enabled': true,
                'ice_servers': [],
              },
            });
          }
          if (path == '/api/camera-relay-sessions/$_relayId/webrtc/session' &&
              req.method == 'POST') {
            return _json(200, {
              'data': {
                'relay_session_id': _relayId,
                'viewer_session_id': _viewerId,
                'offer_sdp': 'v=0\r\ns=synthetic-offer\r\n',
                'ice_servers': [],
                'remote_ice_candidates': [],
                'ice_gathering_state': 'complete',
              },
            });
          }
          if (path.endsWith('/answer')) {
            return _json(200, {
              'data': {
                'relay_session_id': _relayId,
                'viewer_session_id': _viewerId,
                'remote_ice_candidates': [],
                'ice_gathering_state': 'complete',
              },
            });
          }
          if (path ==
                  '/api/camera-relay-sessions/$_relayId/webrtc/session/$_viewerId' &&
              req.method == 'DELETE') {
            closeViewerCalls++;
            return _json(200, {'ok': true});
          }
          if (path == '/api/camera-relay-sessions/$_relayId/close') {
            closeRelayCalls++;
            return _json(200, {
              'data': {
                'id': _relayId,
                'camera_source_id': _camId,
                'status': 'closed',
                'playback_state': 'closed',
                'webrtc_enabled': true,
              },
            });
          }
          if (path == '/api/cameras/$_camId/timeline') {
            return _json(200, {
              'data': {
                'camera_source_id': _camId,
                'from_us': _fixedNow
                    .subtract(const Duration(hours: 2))
                    .microsecondsSinceEpoch,
                'to_us': _fixedNow.microsecondsSinceEpoch,
                'blocks': [],
                'gaps': [],
                'buckets': [],
              },
            });
          }
          return _json(404, {'error': 'not_found'});
        });

        final store = await _seededStore(lockTimeoutSeconds: 0);
        final clock = FakeClock(_fixedNow);
        final container = ProviderContainer(
          overrides: [
            secureKeyValueStoreProvider.overrideWithValue(store),
            mobileHttpClientProvider.overrideWithValue(httpClient),
            deviceAuthProvider.overrideWithValue(const _FakeDeviceAuth()),
            clockProvider.overrideWithValue(clock),
          ],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: const ServiceRadarRouterView(),
          ),
        );
        await tester.pumpAndSettle();

        // Hydration completes locked because timeout == 0; unlock first.
        expect(
          find.byKey(const ValueKey<String>('app_lock_screen')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('app_lock_unlock_button')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey<String>('app_lock_screen')),
          findsNothing,
        );

        final api = CameraApi(
          api: ServiceRadarApi(httpClient: httpClient, now: clock.now),
          httpClient: httpClient,
          baseUri: _baseUri,
          auth: _FakeAuth(),
          requestGate: container
              .read(appLockControllerProvider)
              .runWhenUnlocked,
          now: clock.now,
        );
        final queue = CameraSnapshotQueue(api: api, now: clock.now);
        addTearDown(queue.dispose);

        // Push CameraDetailScreen onto the router navigator.
        final router = container.read(appRouterProvider);
        unawaited(
          Navigator.of(router.routerDelegate.navigatorKey.currentContext!).push(
            MaterialPageRoute<void>(
              builder: (_) => CameraDetailScreen(
                camera: _makeCamera(),
                api: api,
                snapshotQueue: queue,
                baseUri: _baseUri,
                bootstrap: _makeBootstrap(),
                liveRegistry: CameraLiveSessionRegistry(),
                peerFactory: peerFactory,
                hlsPlayerFactory: hlsFactory,
                pipController: container.read(cameraPipControllerProvider),
                isMeteredNetwork: () => false,
                now: _fixedNow,
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(peerFactory.created, hasLength(1));
        peerFactory.created.first.onConnectionState?.call('connected');
        peerFactory.created.first.onFirstFrame?.call();
        await tester.pump();

        // Android offers no explicit PiP button; live playback arms
        // automatic entry on user leave instead.
        expect(
          find.byKey(const ValueKey<String>('camera_pip_button')),
          findsNothing,
        );
        final lastUpdate = calls.lastWhere((c) => c.method == 'updatePiPState');
        expect(lastUpdate.arguments, {'autoEnterAllowed': true});

        // A quality sheet left open over the camera is dismissed when the
        // activity auto-enters and shrinks into the PiP window.
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_quality_button')),
        );
        await tester.pumpAndSettle();
        expect(find.byType(BottomSheet), findsOneWidget);

        await _emitNativePipEvent(tester, {
          'event': 'active',
          'inPipWindow': true,
        });
        await tester.pumpAndSettle();
        expect(find.byType(BottomSheet), findsNothing);

        // A visible Android PiP activity can stay inactive the whole time it
        // is shrunk into the PiP window.
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        await tester.pump();

        // AppLockScreen MUST NOT cover the PiP video window, and WebRTC MUST
        // stay connected without closing the relay.
        expect(
          find.byKey(const ValueKey<String>('app_lock_screen')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey<String>('camera_pip_window_stage')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('pip_fake_webrtc')),
          findsOneWidget,
        );
        expect(closeRelayCalls, 0);
        expect(closeViewerCalls, 0);
        expect(peerFactory.created.first.disposed, isFalse);

        // Restoring PiP into the app locks it under the immediate timeout
        // while the existing peer keeps running behind the lock screen.
        await _emitNativePipEvent(tester, {'event': 'restored'});
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey<String>('app_lock_screen')),
          findsOneWidget,
        );
        expect(peerFactory.created, hasLength(1));
        expect(peerFactory.created.first.disposed, isFalse);

        await tester.tap(
          find.byKey(const ValueKey<String>('app_lock_unlock_button')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey<String>('app_lock_screen')),
          findsNothing,
        );
        expect(peerFactory.created, hasLength(1));
        expect(peerFactory.created.first.disposed, isFalse);

        // Re-enter PiP, background app, and dismiss PiP without returning to foreground.
        await _emitNativePipEvent(tester, {
          'event': 'active',
          'inPipWindow': true,
        });
        for (final state in const [
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.paused,
        ]) {
          tester.binding.handleAppLifecycleStateChanged(state);
        }
        await tester.pump();

        await _emitNativePipEvent(tester, {'event': 'stopped'});
        await tester.pump();

        // AppLockController locks immediately, so the gated relay/viewer
        // close requests wait for unlock while the local WebRTC peer is
        // released right away.
        expect(container.read(appLockControllerProvider).isLocked, isTrue);
        expect(container.read(appLockStateProvider).isLocked, isTrue);
        expect(peerFactory.created.first.disposed, isTrue);
        expect(closeViewerCalls, 0);
        expect(closeRelayCalls, 0);

        for (final state in const [
          AppLifecycleState.hidden,
          AppLifecycleState.inactive,
          AppLifecycleState.resumed,
        ]) {
          tester.binding.handleAppLifecycleStateChanged(state);
        }
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey<String>('app_lock_screen')),
          findsOneWidget,
        );
        expect(closeViewerCalls, 0);
        expect(closeRelayCalls, 0);

        await tester.tap(
          find.byKey(const ValueKey<String>('app_lock_unlock_button')),
        );
        await tester.pumpAndSettle();
        expect(closeViewerCalls, 1);
        expect(closeRelayCalls, 1);
      },
    );

    testWidgets(
      'recorded HLS playback follows native iOS PiP progress into the next window and syncs position on restore and dismissal',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        final hlsFactory = h.hlsFactory;
        final calls = h.calls;
        final playbackBodies = h.playbackBodies;
        final pipController = h.pipController;

        // Enter recorded HLS playback.
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(hlsFactory.created, hasLength(1));
        final player = hlsFactory.created.first;
        expect(player.isPlaying, isTrue);

        // Start iOS PiP (floating native overlay, inPipWindow: false).
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        // Dart video_player pauses while native AVPlayer drives iOS PiP.
        expect(player.isPlaying, isFalse);

        // Background lifecycle during PiP does not exit recording mode.
        _dispatchBackgroundLifecycle(tester);
        await tester.pump();
        expect(find.text('Back to live'), findsOneWidget);
        expect(h.playbackRequests, 1);

        // Native AVPlayer reports progress within 60s of the 10-minute
        // window end, so the next window is prefetched without Dart playback.
        await h.emitNativeEvent(tester, {
          'event': 'progress',
          'inPipWindow': false,
          'positionMs': const Duration(minutes: 9, seconds: 30).inMilliseconds,
          'isPlaying': true,
        });
        await tester.pump();
        expect(h.playbackRequests, 2);

        // The native item ends: the prefetched window becomes active and
        // the native PiP player is pointed at it while PiP stays open. No
        // inline player is built while the app is in the background; the
        // replacement is created on restore and is still initializing,
        // although its video controller already reports initialized.
        hlsFactory
          ..holdInitialization = true
          ..reportInitializedBeforeReady = true;
        await h.emitNativeEvent(tester, {
          'event': 'ended',
          'inPipWindow': false,
          'positionMs': const Duration(minutes: 10).inMilliseconds,
          'isPlaying': false,
        });
        await tester.pump();
        expect(hlsFactory.created, hasLength(1));
        final lastUpdate = calls.lastWhere((c) => c.method == 'updatePiPState');
        expect(
          (lastUpdate.arguments as Map)['playlistUrl'],
          contains('synthetic-ticket-2'),
        );
        expect(calls.where((c) => c.method == 'exitPiP'), isEmpty);
        expect(pipController.isPipActive, isTrue);

        // Restore from iOS PiP with native playback progress.
        await h.emitNativeEvent(tester, {
          'event': 'restored',
          'inPipWindow': false,
          'positionMs': 95000,
          'isPlaying': true,
        });
        _dispatchForegroundLifecycle(tester);
        await tester.pump();
        expect(hlsFactory.created, hasLength(2));
        final nextPlayer = hlsFactory.created.last;
        expect(nextPlayer.uri.path, contains('synthetic-ticket-2'));
        expect(nextPlayer.seeks, isEmpty);
        expect(nextPlayer.isPlaying, isFalse);

        // Once initialized, the replacement resumes where native playback
        // stopped and in the state native playback reported.
        hlsFactory
          ..holdInitialization = false
          ..reportInitializedBeforeReady = false;
        nextPlayer.initGate!.complete();
        await tester.pump();
        await tester.pump();

        expect(nextPlayer.seeks.last, const Duration(seconds: 95));
        expect(nextPlayer.isPlaying, isTrue);

        // Closing the PiP window in the foreground (no restore) keeps the
        // inline player paused at the position native playback reached.
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();

        // While AVKit is still entering PiP with the captured position, the
        // inline controls cannot pause or seek the player underneath it.
        final seeksWhileEntering = nextPlayer.seeks.length;
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_play_pause_button')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_back_10_button')),
        );
        await tester.pump();
        expect(nextPlayer.isPlaying, isTrue);
        expect(nextPlayer.seeks, hasLength(seeksWhileEntering));
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        expect(nextPlayer.isPlaying, isFalse);

        // While the native overlay drives the recording, the inline controls
        // cannot start or seek the paused Dart player underneath it.
        final seeksBeforeControls = nextPlayer.seeks.length;
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_play_pause_button')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_forward_10_button')),
        );
        await tester.pump();
        expect(nextPlayer.isPlaying, isFalse);
        expect(nextPlayer.seeks, hasLength(seeksBeforeControls));

        await h.emitNativeEvent(tester, {
          'event': 'stopped',
          'inPipWindow': false,
          'positionMs': 140000,
          'isPlaying': true,
        });
        expect(nextPlayer.seeks.last, const Duration(seconds: 140));
        expect(nextPlayer.isPlaying, isFalse);

        // Native playback refused with an expired ticket renews the window;
        // any other native failure ends PiP instead of renewing forever.
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        final requestsBeforeFailure = h.playbackRequests;
        await h.emitNativeEvent(tester, {
          'event': 'failed',
          'inPipWindow': false,
          'positionMs': 30000,
          'authError': true,
        });
        await tester.pump();
        expect(h.playbackRequests, requestsBeforeFailure + 1);
        expect(
          playbackBodies.last['from_us'],
          (playbackBodies[1]['from_us']! as int) +
              const Duration(seconds: 30).inMicroseconds,
        );
        expect(calls.where((c) => c.method == 'exitPiP'), isEmpty);

        await h.emitNativeEvent(tester, {
          'event': 'failed',
          'inPipWindow': false,
          'positionMs': 0,
          'authError': false,
        });
        await tester.pump();
        expect(h.playbackRequests, requestsBeforeFailure + 1);
        expect(calls.where((c) => c.method == 'exitPiP'), hasLength(1));

        // The failed recording is no longer offered for PiP until a fresh
        // window is loaded.
        await tester.pump();
        expect(
          find.byKey(const ValueKey<String>('camera_pip_button')),
          findsNothing,
        );
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        // An expired ticket whose renewal is refused ends PiP instead of
        // leaving a failed native player open with App Lock deferred.
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        h.rejectPlayback = true;
        final requestsBeforeRefusal = h.playbackRequests;
        await h.emitNativeEvent(tester, {
          'event': 'failed',
          'inPipWindow': false,
          'positionMs': 5000,
          'authError': true,
        });
        await tester.pump();
        await tester.pump();
        expect(h.playbackRequests, requestsBeforeRefusal + 1);
        expect(calls.where((c) => c.method == 'exitPiP'), hasLength(2));
        expect(pipController.isPipActiveOrEntering, isFalse);
        expect(
          find.byKey(const ValueKey<String>('camera_pip_button')),
          findsNothing,
        );

        // A ticket renewal still in flight when PiP is dismissed in the
        // foreground does not restart the inline player once it resolves.
        h.rejectPlayback = false;
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        for (final positionMs in [20000, 21000]) {
          await h.emitNativeEvent(tester, {
            'event': 'progress',
            'inPipWindow': false,
            'positionMs': positionMs,
            'isPlaying': true,
          });
        }
        final gate = Completer<void>();
        h.playbackGate = gate;
        final playersBeforeRenewal = hlsFactory.created.length;
        await h.emitNativeEvent(tester, {
          'event': 'failed',
          'inPipWindow': false,
          'positionMs': 20000,
          'authError': true,
        });
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'stopped',
          'inPipWindow': false,
          'positionMs': 20000,
          'isPlaying': true,
        });
        h.playbackGate = null;
        gate.complete();
        await tester.pump();
        await tester.pump();
        expect(hlsFactory.created, hasLength(playersBeforeRenewal + 1));
        expect(hlsFactory.created.last.isInitialized, isTrue);
        expect(hlsFactory.created.last.isPlaying, isFalse);

        // Media that keeps refusing freshly issued tickets stops renewing
        // after two attempts without advancing playback and ends PiP, even
        // when each replacement briefly reports that it is playing.
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        for (final positionMs in [1000, 2000]) {
          await h.emitNativeEvent(tester, {
            'event': 'progress',
            'inPipWindow': false,
            'positionMs': positionMs,
            'isPlaying': true,
          });
        }
        final requestsBeforeRefusals = h.playbackRequests;
        final exitsBeforeRefusals = calls
            .where((c) => c.method == 'exitPiP')
            .length;
        for (var attempt = 0; attempt < 3; attempt++) {
          await h.emitNativeEvent(tester, {
            'event': 'progress',
            'inPipWindow': false,
            'positionMs': 0,
            'isPlaying': true,
          });
          await h.emitNativeEvent(tester, {
            'event': 'failed',
            'inPipWindow': false,
            'positionMs': 1000,
            'authError': true,
          });
          await tester.pump();
          await tester.pump();
        }
        expect(h.playbackRequests, requestsBeforeRefusals + 2);
        expect(
          calls.where((c) => c.method == 'exitPiP'),
          hasLength(exitsBeforeRefusals + 1),
        );
      },
    );

    testWidgets(
      'restoring iOS PiP renews an inline player that expired at the native playback position',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
          overlayDetectionOffset: const Duration(seconds: 95),
        );
        final hlsFactory = h.hlsFactory;
        final playbackBodies = h.playbackBodies;
        final inlineVideo = find.byKey(const ValueKey('pip_fake_hls'));
        final overlay = find.byKey(
          const ValueKey<String>('camera_detection_overlay'),
        );
        expect(_stageSnapshot, findsOneWidget);

        // Enter recorded HLS playback.
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(hlsFactory.created, hasLength(1));
        final player = hlsFactory.created.first;
        expect(player.isPlaying, isTrue);
        expect(inlineVideo, findsOneWidget);
        expect(_stageSnapshot, findsNothing);

        // Start iOS PiP (floating native overlay, inPipWindow: false).
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        // Dart video_player pauses while native AVPlayer drives iOS PiP.
        expect(player.isPlaying, isFalse);

        player.ticketExpired = true;
        player.onStateChanged!();
        await tester.pump();
        expect(h.playbackRequests, 1);

        await h.emitNativeEvent(tester, {
          'event': 'progress',
          'inPipWindow': false,
          'positionMs': 95000,
          'isPlaying': true,
        });
        hlsFactory.holdInitialization = true;
        await h.emitNativeEvent(tester, {
          'event': 'restored',
          'inPipWindow': false,
          'positionMs': 95000,
          'isPlaying': true,
        });
        await tester.pump();
        await tester.pump();

        expect(h.playbackRequests, 2);
        expect(
          playbackBodies.last['from_us'],
          (playbackBodies.first['from_us']! as int) +
              const Duration(seconds: 95).inMicroseconds,
        );
        final replacement = hlsFactory.created.last;
        expect(replacement, isNot(same(player)));
        expect(replacement.isInitialized, isFalse);
        expect(_stageSnapshot, findsNothing);
        expect(inlineVideo, findsNothing);
        expect(overlay, findsNothing);

        replacement.initGate!.complete();
        await tester.pump();
        await tester.pump();
        expect(inlineVideo, findsOneWidget);
        expect(_stageSnapshot, findsNothing);
      },
    );

    testWidgets(
      'a replacement inline player that fails initialization after restore renews at the restored position',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        final hlsFactory = h.hlsFactory;
        final playbackBodies = h.playbackBodies;

        // Enter recorded HLS playback.
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(hlsFactory.created, hasLength(1));
        final player = hlsFactory.created.first;
        expect(player.isPlaying, isTrue);

        // Start iOS PiP (floating native overlay, inPipWindow: false).
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        // Dart video_player pauses while native AVPlayer drives iOS PiP.
        expect(player.isPlaying, isFalse);

        hlsFactory.holdInitialization = true;
        await h.emitNativeEvent(tester, {
          'event': 'failed',
          'inPipWindow': false,
          'positionMs': 30000,
          'authError': true,
        });
        await tester.pump();
        await tester.pump();
        expect(h.playbackRequests, 2);
        final replacement = hlsFactory.created.last;
        expect(replacement.isInitialized, isFalse);

        await h.emitNativeEvent(tester, {
          'event': 'restored',
          'inPipWindow': false,
          'positionMs': 95000,
          'isPlaying': true,
        });
        replacement.ticketExpired = true;
        replacement.initGate!.complete();
        await tester.pump();
        await tester.pump();

        expect(h.playbackRequests, 3);
        expect(
          playbackBodies.last['from_us'],
          (playbackBodies[1]['from_us']! as int) +
              const Duration(seconds: 95).inMicroseconds,
        );
      },
    );

    testWidgets(
      'a replacement inline player whose restore seek hits an expired ticket renews at the restored position',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        final hlsFactory = h.hlsFactory;
        final playbackBodies = h.playbackBodies;

        // Enter recorded HLS playback.
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(hlsFactory.created, hasLength(1));
        final player = hlsFactory.created.first;
        expect(player.isPlaying, isTrue);

        // Start iOS PiP (floating native overlay, inPipWindow: false).
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        // Dart video_player pauses while native AVPlayer drives iOS PiP.
        expect(player.isPlaying, isFalse);

        hlsFactory.holdInitialization = true;
        await h.emitNativeEvent(tester, {
          'event': 'failed',
          'inPipWindow': false,
          'positionMs': 30000,
          'authError': true,
        });
        await tester.pump();
        await tester.pump();
        expect(h.playbackRequests, 2);
        final replacement = hlsFactory.created.last;
        expect(replacement.isInitialized, isFalse);

        await h.emitNativeEvent(tester, {
          'event': 'restored',
          'inPipWindow': false,
          'positionMs': 95000,
          'isPlaying': true,
        });
        await tester.pump();
        expect(_stageSnapshot, findsNothing);
        expect(find.byKey(const ValueKey('pip_fake_hls')), findsNothing);
        final renewalGate = h.playbackGate = Completer<void>();
        replacement.seekExpiresTicket = true;
        replacement.initGate!.complete();
        await tester.pump();
        await tester.pump();
        expect(replacement.playCount, 0);
        expect(_stageSnapshot, findsNothing);
        expect(find.byKey(const ValueKey('pip_fake_hls')), findsNothing);
        h.playbackGate = null;
        renewalGate.complete();
        await tester.pump();

        expect(h.playbackRequests, 3);
        expect(
          playbackBodies.last['from_us'],
          (playbackBodies[1]['from_us']! as int) +
              const Duration(seconds: 95).inMicroseconds,
        );
      },
    );

    testWidgets(
      'dismissing iOS PiP in the background defers the inline seek until the app returns',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        final hlsFactory = h.hlsFactory;

        // Enter recorded HLS playback.
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(hlsFactory.created, hasLength(1));
        final player = hlsFactory.created.first;
        expect(player.isPlaying, isTrue);

        // Start iOS PiP (floating native overlay, inPipWindow: false).
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        // Dart video_player pauses while native AVPlayer drives iOS PiP.
        expect(player.isPlaying, isFalse);

        _dispatchBackgroundLifecycle(tester);
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'stopped',
          'inPipWindow': false,
          'positionMs': 95000,
          'isPlaying': false,
        });
        await tester.pump();
        expect(player.seeks, isEmpty);

        _dispatchForegroundLifecycle(tester);
        await tester.pump();
        expect(player.seeks, [const Duration(seconds: 95)]);
        expect(player.isPlaying, isFalse);
        expect(h.playbackRequests, 1);
      },
    );

    testWidgets(
      'resuming after the App Lock timeout lapsed never seeks or rebuilds the inline player',
      (tester) async {
        final appLock = AppLockController(
          authProvider: const _FakeDeviceAuth(),
          initialTimeoutSeconds: 60,
        );
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
          isAppLocked: () => appLock.isLocked,
          waitUntilUnlocked: appLock.waitUntilUnlocked,
        );
        // Enter recorded HLS playback and start iOS PiP (floating overlay).
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = h.hlsFactory.created.single;
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        expect(player.isPlaying, isFalse);

        _dispatchBackgroundLifecycle(tester);
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'stopped',
          'inPipWindow': false,
          'positionMs': 95000,
          'isPlaying': false,
        });
        appLock.onBackground(_fixedNow);
        expect(
          appLock.onForeground(_fixedNow.add(const Duration(minutes: 2))),
          isTrue,
        );
        _dispatchForegroundLifecycle(tester);
        await tester.pump();
        await tester.pump();

        expect(player.seeks, isEmpty);
        expect(h.hlsFactory.created, hasLength(1));
        expect(h.playbackRequests, 1);

        // Unlocking completes the deferred handoff once, still paused.
        expect(await appLock.unlock(), isTrue);
        await tester.pump();
        await tester.pump();
        expect(player.seeks, [const Duration(seconds: 95)]);
        expect(player.isPlaying, isFalse);
        expect(h.hlsFactory.created, hasLength(1));
      },
    );

    testWidgets(
      'a deferred handoff from a superseded recording never restarts a newly selected recording the operator paused',
      (tester) async {
        var locked = false;
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
          isAppLocked: () => locked,
        );
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        _dispatchBackgroundLifecycle(tester);
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'stopped',
          'inPipWindow': false,
          'positionMs': 95000,
          'isPlaying': true,
        });
        locked = true;
        _dispatchForegroundLifecycle(tester);
        await tester.pump();
        locked = false;

        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final selected = h.hlsFactory.created.last;
        expect(selected.isPlaying, isTrue);
        await tester.tap(find.byIcon(Icons.pause_rounded));
        await tester.pump();
        expect(selected.isPlaying, isFalse);
        final playsBefore = selected.playCount;

        _dispatchBackgroundLifecycle(tester);
        await tester.pump();
        _dispatchForegroundLifecycle(tester);
        await tester.pump();
        await tester.pump();
        expect(selected.isPlaying, isFalse);
        expect(selected.playCount, playsBefore);
        expect(selected.seeks, isEmpty);
      },
    );

    testWidgets(
      'iOS PiP re-entry waits for the restored handoff seek and then carries the restored position and play intent',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
          overlayDetectionOffset: const Duration(seconds: 15),
        );
        final pipButton = find.byKey(
          const ValueKey<String>('camera_pip_button'),
        );
        final inlineVideo = find.byKey(const ValueKey('pip_fake_hls'));
        final overlay = find.byKey(
          const ValueKey<String>('camera_detection_overlay'),
        );
        Duration scrubberPosition() => tester
            .widget<CameraPlaybackScrubber>(find.byType(CameraPlaybackScrubber))
            .position;
        expect(_stageSnapshot, findsOneWidget);
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = h.hlsFactory.created.single;
        player.currentPosition = const Duration(seconds: 15);
        await tester.pump();
        expect(overlay, findsOneWidget);
        expect(find.text('Boxes (1)'), findsOneWidget);
        expect(_stageSnapshot, findsNothing);
        await tester.tap(pipButton);
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        expect(player.isPlaying, isFalse);

        final seekGate = player.seekGate = Completer<void>();
        await h.emitNativeEvent(tester, {
          'event': 'restored',
          'inPipWindow': false,
          'positionMs': 95000,
          'isPlaying': true,
        });
        await tester.pump();
        expect(pipButton, findsNothing);
        expect(player.position, const Duration(seconds: 15));
        expect(scrubberPosition(), const Duration(seconds: 95));
        expect(inlineVideo, findsNothing);
        expect(overlay, findsNothing);
        expect(find.text('Boxes'), findsOneWidget);
        expect(_stageSnapshot, findsNothing);

        final playsBefore = player.playCount;
        await tester.tap(find.byIcon(Icons.forward_10_rounded));
        await tester.tap(find.byIcon(Icons.play_arrow_rounded));
        await tester.pump();
        expect(player.playCount, playsBefore);
        expect(player.isPlaying, isFalse);

        seekGate.complete();
        await tester.pump();
        await tester.pump();
        expect(player.seeks, [const Duration(seconds: 95)]);
        expect(player.isPlaying, isTrue);
        expect(inlineVideo, findsOneWidget);
        expect(scrubberPosition(), const Duration(seconds: 95));
        await tester.tap(pipButton);
        await tester.pump();
        final reentry =
            (h.calls.lastWhere((c) => c.method == 'enterPiP').arguments as Map)
                .cast<String, Object?>();
        expect(reentry['positionMs'], 95000);
        expect(reentry['isPlaying'], isTrue);
      },
    );

    testWidgets(
      'a failed iOS PiP handoff seek surfaces the playback error instead of waiting forever',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
          overlayDetectionOffset: const Duration(seconds: 15),
        );
        final inlineVideo = find.byKey(const ValueKey('pip_fake_hls'));
        final overlay = find.byKey(
          const ValueKey<String>('camera_detection_overlay'),
        );
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = h.hlsFactory.created.single;
        player.currentPosition = const Duration(seconds: 15);
        await tester.pump();
        expect(inlineVideo, findsOneWidget);
        expect(overlay, findsOneWidget);
        expect(find.text('Boxes (1)'), findsOneWidget);
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });

        final seekGate = player.seekGate = Completer<void>();
        await h.emitNativeEvent(tester, {
          'event': 'restored',
          'inPipWindow': false,
          'positionMs': 95000,
          'isPlaying': true,
        });
        await tester.pump();
        expect(find.text('Could not play this recording.'), findsNothing);

        seekGate.completeError(StateError('seek failed'));
        await tester.pump();
        await tester.pump();
        expect(find.text('Could not play this recording.'), findsOneWidget);
        expect(player.isPlaying, isFalse);
        expect(player.position, const Duration(seconds: 15));
        expect(inlineVideo, findsNothing);
        expect(overlay, findsNothing);
        expect(_stageSnapshot, findsNothing);
        expect(find.text('Boxes'), findsOneWidget);
        expect(find.text('Boxes (1)'), findsNothing);
        expect(
          tester
              .widget<CameraPlaybackScrubber>(
                find.byType(CameraPlaybackScrubber),
              )
              .position,
          const Duration(seconds: 95),
        );
      },
    );

    Future<_PipFakeHlsPlayer> restoreWithSlowSeek(
      WidgetTester tester,
      _RecordingHarness h,
      Completer<void> seekGate,
    ) async {
      await tester.tap(find.text('Recorded, 10 min'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      final player = h.hlsFactory.created.single;
      await tester.tap(find.byKey(const ValueKey<String>('camera_pip_button')));
      await tester.pump();
      await h.emitNativeEvent(tester, {
        'event': 'active',
        'inPipWindow': false,
      });
      player.seekGate = seekGate;
      await h.emitNativeEvent(tester, {
        'event': 'restored',
        'inPipWindow': false,
        'positionMs': 95000,
        'isPlaying': true,
      });
      await tester.pump();
      _dispatchBackgroundLifecycle(tester);
      await tester.pump();
      return player;
    }

    testWidgets(
      'a restored iOS handoff seek that completes behind App Lock waits for unlock before playing',
      (tester) async {
        var locked = false;
        final unlocked = Completer<void>();
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
          isAppLocked: () => locked,
          waitUntilUnlocked: () => unlocked.future,
        );
        final seekGate = Completer<void>();
        final player = await restoreWithSlowSeek(tester, h, seekGate);

        locked = true;
        _dispatchForegroundLifecycle(tester);
        await tester.pump();
        seekGate.complete();
        await tester.pump();
        await tester.pump();
        expect(player.seeks, [const Duration(seconds: 95)]);
        expect(player.isPlaying, isFalse);

        locked = false;
        unlocked.complete();
        await tester.pump();
        await tester.pump();
        expect(player.seeks, [const Duration(seconds: 95)]);
        expect(player.isPlaying, isTrue);
      },
    );

    testWidgets(
      'a restored iOS handoff seek that completes in the background resumes playback when the app returns',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        final seekGate = Completer<void>();
        final player = await restoreWithSlowSeek(tester, h, seekGate);

        seekGate.complete();
        await tester.pump();
        await tester.pump();
        expect(player.isPlaying, isFalse);

        _dispatchForegroundLifecycle(tester);
        await tester.pump();
        await tester.pump();
        expect(player.seeks, [const Duration(seconds: 95)]);
        expect(player.isPlaying, isTrue);
      },
    );

    testWidgets(
      'restoring iOS PiP while the app is still in the background seeks once, after the app resumes',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        // Enter recorded HLS playback and start iOS PiP (floating overlay).
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = h.hlsFactory.created.single;
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        expect(player.isPlaying, isFalse);

        _dispatchBackgroundLifecycle(tester);
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'restored',
          'inPipWindow': false,
          'positionMs': 95000,
          'isPlaying': true,
        });
        await tester.pump();
        expect(player.seeks, isEmpty);
        expect(player.isPlaying, isFalse);

        _dispatchForegroundLifecycle(tester);
        await tester.pump();
        await tester.pump();
        expect(player.seeks, [const Duration(seconds: 95)]);
        expect(player.isPlaying, isTrue);
      },
    );

    testWidgets(
      'returning to the app during iOS PiP after a background rollover keeps the native position for renewal',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        // Enter recorded HLS playback and start iOS PiP (floating overlay).
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = h.hlsFactory.created.single;
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        expect(player.isPlaying, isFalse);

        _dispatchBackgroundLifecycle(tester);
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'progress',
          'inPipWindow': false,
          'positionMs': const Duration(minutes: 9, seconds: 30).inMilliseconds,
          'isPlaying': true,
        });
        await tester.pump();
        expect(h.playbackRequests, 2);
        await h.emitNativeEvent(tester, {
          'event': 'ended',
          'inPipWindow': false,
          'positionMs': const Duration(minutes: 10).inMilliseconds,
          'isPlaying': false,
        });
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'progress',
          'inPipWindow': false,
          'positionMs': 30000,
          'isPlaying': true,
        });

        // The operator returns to the app while the floating player keeps
        // playing the replacement window.
        _dispatchForegroundLifecycle(tester);
        await tester.pump();
        await tester.pump();

        await h.emitNativeEvent(tester, {
          'event': 'failed',
          'inPipWindow': false,
          'authError': true,
        });
        await tester.pump();
        await tester.pump();
        expect(h.playbackRequests, 3);
        expect(
          h.playbackBodies.last['from_us'],
          (h.playbackBodies[1]['from_us']! as int) +
              const Duration(seconds: 30).inMicroseconds,
        );
      },
    );

    testWidgets(
      'restoring iOS PiP after the last recorded window ended keeps the recording stopped',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });

        // Native playback rolls over into the window that reaches the end of
        // recorded coverage.
        await h.emitNativeEvent(tester, {
          'event': 'progress',
          'inPipWindow': false,
          'positionMs': const Duration(minutes: 9, seconds: 30).inMilliseconds,
          'isPlaying': true,
        });
        await tester.pump();
        expect(h.playbackRequests, 2);
        await h.emitNativeEvent(tester, {
          'event': 'ended',
          'inPipWindow': false,
          'positionMs': const Duration(minutes: 10).inMilliseconds,
          'isPlaying': false,
        });
        await tester.pump();
        await tester.pump();
        final lastPlayer = h.hlsFactory.created.last;
        expect(lastPlayer.uri.path, contains('synthetic-ticket-2'));
        final lastWindow = Duration(
          microseconds:
              (h.playbackBodies[1]['to_us']! as int) -
              (h.playbackBodies[1]['from_us']! as int),
        );
        lastPlayer.totalDuration = lastWindow;

        // The final window plays to its end: no further ticket exists.
        await h.emitNativeEvent(tester, {
          'event': 'progress',
          'inPipWindow': false,
          'positionMs':
              (lastWindow - const Duration(seconds: 30)).inMilliseconds,
          'isPlaying': true,
        });
        await tester.pump();
        bool transportPlaying() => tester
            .widget<CameraRecordedTransportBar>(
              find.byType(CameraRecordedTransportBar),
            )
            .isPlaying;
        String shownTimestamp() => tester
            .widgetList<Text>(find.byType(Text))
            .map((t) => t.data ?? '')
            .firstWhere((t) => t.startsWith('Recorded today, '));
        expect(transportPlaying(), isTrue);
        final lastSampleTimestamp = shownTimestamp();

        await h.emitNativeEvent(tester, {
          'event': 'ended',
          'inPipWindow': false,
          'positionMs': lastWindow.inMilliseconds,
          'isPlaying': false,
        });
        await tester.pump();
        expect(h.playbackRequests, 2);
        expect(transportPlaying(), isFalse);
        expect(shownTimestamp(), isNot(lastSampleTimestamp));

        // Native keeps reporting the ended item as stopped.
        await h.emitNativeEvent(tester, {
          'event': 'progress',
          'inPipWindow': false,
          'positionMs': lastWindow.inMilliseconds,
          'isPlaying': false,
        });
        await tester.pump();
        expect(transportPlaying(), isFalse);

        await h.emitNativeEvent(tester, {
          'event': 'restored',
          'inPipWindow': false,
          'positionMs': lastWindow.inMilliseconds,
          'isPlaying': true,
        });
        await tester.pump();
        await tester.pump();

        expect(lastPlayer.seeks.last, lastWindow);
        expect(lastPlayer.playCount, 0);
        expect(lastPlayer.isPlaying, isFalse);
      },
    );

    testWidgets(
      'a ticket renewal that completes after background PiP dismissal waits for the app to return before building a player',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        final hlsFactory = h.hlsFactory;

        // Enter recorded HLS playback.
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(hlsFactory.created, hasLength(1));
        final player = hlsFactory.created.first;
        expect(player.isPlaying, isTrue);

        // Start iOS PiP (floating native overlay, inPipWindow: false).
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        // Dart video_player pauses while native AVPlayer drives iOS PiP.
        expect(player.isPlaying, isFalse);

        _dispatchBackgroundLifecycle(tester);
        await tester.pump();
        final renewalGate = h.playbackGate = Completer<void>();
        await h.emitNativeEvent(tester, {
          'event': 'failed',
          'inPipWindow': false,
          'positionMs': 30000,
          'authError': true,
        });
        await tester.pump();
        expect(h.playbackRequests, 2);
        await h.emitNativeEvent(tester, {
          'event': 'stopped',
          'inPipWindow': false,
          'positionMs': 30000,
          'isPlaying': false,
        });
        h.playbackGate = null;
        renewalGate.complete();
        await tester.pump();
        await tester.pump();
        expect(hlsFactory.created, hasLength(1));

        _dispatchForegroundLifecycle(tester);
        await tester.pump();
        await tester.pump();
        expect(hlsFactory.created, hasLength(2));
        final replacement = hlsFactory.created.last;
        expect(replacement.uri.path, contains('synthetic-ticket-2'));
        expect(replacement.isPlaying, isFalse);
        expect(h.playbackRequests, 2);
      },
    );

    testWidgets(
      'a recording whose renewal was refused during background iOS PiP is not resumed on foregrounding',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        final hlsFactory = h.hlsFactory;
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = hlsFactory.created.single;

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        _dispatchBackgroundLifecycle(tester);
        await tester.pump();

        h.rejectPlayback = true;
        await h.emitNativeEvent(tester, {
          'event': 'failed',
          'inPipWindow': false,
          'positionMs': 30000,
          'authError': true,
        });
        await tester.pump();
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'stopped',
          'inPipWindow': false,
          'positionMs': 30000,
          'isPlaying': false,
        });
        await tester.pump();
        final seeksBeforeResume = List.of(player.seeks);

        _dispatchForegroundLifecycle(tester);
        await tester.pump();
        await tester.pump();
        expect(hlsFactory.created, hasLength(1));
        expect(player.seeks, seeksBeforeResume);
        expect(player.playCount, 1);
        expect(find.text('Could not play this recording.'), findsOneWidget);
      },
    );

    testWidgets(
      'an expired native PiP ticket stops showing playback while renewal runs',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        await h.emitNativeEvent(tester, {
          'event': 'progress',
          'inPipWindow': false,
          'positionMs': 30000,
          'isPlaying': true,
        });
        await tester.pump();
        expect(find.text('Playing in Picture-in-Picture'), findsOneWidget);

        final renewalGate = h.playbackGate = Completer<void>();
        await h.emitNativeEvent(tester, {
          'event': 'failed',
          'inPipWindow': false,
          'positionMs': 31000,
          'authError': true,
        });
        await tester.pump();
        expect(find.text('Paused in Picture-in-Picture'), findsOneWidget);
        expect(
          tester
              .widget<CameraRecordedTransportBar>(
                find.byType(CameraRecordedTransportBar),
              )
              .isPlaying,
          isFalse,
        );
        renewalGate.complete();
        await tester.pump();
        await tester.pump();
      },
    );

    testWidgets(
      'a renewal refused while the restored handoff seek is pending never starts the failed recording',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = h.hlsFactory.created.single;
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        final playsBefore = player.playCount;

        final seekGate = player.seekGate = Completer<void>();
        await h.emitNativeEvent(tester, {
          'event': 'restored',
          'inPipWindow': false,
          'positionMs': 30000,
          'isPlaying': true,
        });
        await tester.pump();
        expect(player.seekRequests, [const Duration(seconds: 30)]);
        expect(player.seeks, isEmpty);

        h.rejectPlayback = true;
        final renewalGate = h.playbackGate = Completer<void>();
        player.ticketExpired = true;
        player.onStateChanged!();
        await tester.pump();
        expect(find.text('Could not play this recording.'), findsNothing);

        renewalGate.complete();
        await tester.pump();
        await tester.pump();
        expect(find.text('Could not play this recording.'), findsOneWidget);

        player.ticketExpired = false;
        seekGate.complete();
        await tester.pump();
        await tester.pump();
        expect(player.seeks, [const Duration(seconds: 30)]);
        expect(player.playCount, playsBefore);
        expect(player.isPlaying, isFalse);
        expect(find.text('Could not play this recording.'), findsOneWidget);
      },
    );

    testWidgets(
      'a superseded replacement that finishes initializing while renewal is pending never plays',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        final hlsFactory = h.hlsFactory;
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });

        hlsFactory.holdInitialization = true;
        await h.emitNativeEvent(tester, {
          'event': 'failed',
          'inPipWindow': false,
          'positionMs': 30000,
          'authError': true,
        });
        await tester.pump();
        await tester.pump();
        expect(hlsFactory.created, hasLength(2));
        final replacement = hlsFactory.created.last
          ..currentPosition = Duration.zero;
        expect(replacement.isInitialized, isFalse);

        h.rejectPlayback = true;
        final renewalGate = h.playbackGate = Completer<void>();
        await h.emitNativeEvent(tester, {
          'event': 'failed',
          'inPipWindow': false,
          'positionMs': 0,
          'authError': true,
        });
        await h.emitNativeEvent(tester, {
          'event': 'restored',
          'inPipWindow': false,
          'positionMs': 0,
          'isPlaying': true,
        });
        await tester.pump();

        replacement.initGate!.complete();
        await tester.pump();
        await tester.pump();
        expect(replacement.isInitialized, isTrue);
        expect(replacement.playCount, 0);

        renewalGate.complete();
        await tester.pump();
        await tester.pump();
        expect(replacement.playCount, 0);
        expect(replacement.isPlaying, isFalse);
        expect(find.text('Could not play this recording.'), findsOneWidget);
      },
    );

    testWidgets(
      'restoring PiP at the inline position while renewal is pending never starts the old player',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = h.hlsFactory.created.single;
        player.currentPosition = const Duration(seconds: 15);
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        expect(player.isPlaying, isFalse);
        final playsBefore = player.playCount;

        h.rejectPlayback = true;
        final renewalGate = h.playbackGate = Completer<void>();
        await h.emitNativeEvent(tester, {
          'event': 'failed',
          'inPipWindow': false,
          'positionMs': 15000,
          'authError': true,
        });
        await h.emitNativeEvent(tester, {
          'event': 'restored',
          'inPipWindow': false,
          'positionMs': 15000,
          'isPlaying': true,
        });
        await tester.pump();
        await tester.pump();
        expect(player.playCount, playsBefore);
        expect(player.isPlaying, isFalse);

        renewalGate.complete();
        await tester.pump();
        await tester.pump();
        expect(player.playCount, playsBefore);
        expect(player.isPlaying, isFalse);
        expect(find.text('Could not play this recording.'), findsOneWidget);
      },
    );

    testWidgets(
      'restoring PiP while renewal is pending resumes on the renewed recording once renewal succeeds',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = h.hlsFactory.created.single;
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        final playsBefore = player.playCount;

        final renewalGate = h.playbackGate = Completer<void>();
        await h.emitNativeEvent(tester, {
          'event': 'failed',
          'inPipWindow': false,
          'positionMs': 15000,
          'authError': true,
        });
        await h.emitNativeEvent(tester, {
          'event': 'restored',
          'inPipWindow': false,
          'positionMs': 15000,
          'isPlaying': true,
        });
        await tester.pump();
        expect(player.playCount, playsBefore);

        renewalGate.complete();
        await tester.pump();
        await tester.pump();
        await tester.pump();
        expect(h.hlsFactory.created, hasLength(2));
        final renewed = h.hlsFactory.created.last;
        expect(renewed.uri.path, contains('synthetic-ticket-2'));
        expect(renewed.isPlaying, isTrue);
        expect(player.playCount, playsBefore);
      },
    );

    testWidgets(
      'a replacement player that fails to initialize during native PiP is recreated when PiP restores',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        final hlsFactory = h.hlsFactory;
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });

        hlsFactory.holdInitialization = true;
        await h.emitNativeEvent(tester, {
          'event': 'failed',
          'inPipWindow': false,
          'positionMs': 30000,
          'authError': true,
        });
        await tester.pump();
        await tester.pump();
        expect(hlsFactory.created, hasLength(2));
        final replacement = hlsFactory.created.last;
        hlsFactory.holdInitialization = false;
        replacement.initGate!.completeError(StateError('decoder failed'));
        await tester.pump();
        await tester.pump();
        expect(replacement.disposed, isTrue);

        await h.emitNativeEvent(tester, {
          'event': 'restored',
          'inPipWindow': false,
          'positionMs': 40000,
          'isPlaying': true,
        });
        await tester.pump();
        await tester.pump();
        expect(hlsFactory.created, hasLength(3));
        final recreated = hlsFactory.created.last;
        expect(recreated.uri, replacement.uri);
        expect(recreated.seeks, [const Duration(seconds: 40)]);
        expect(recreated.isPlaying, isTrue);
        expect(
          find.byKey(const ValueKey<String>('camera_pip_button')),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'a replacement player that finishes initializing after native PiP failed never seeks or plays the failed recording',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        final hlsFactory = h.hlsFactory;
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });

        hlsFactory.holdInitialization = true;
        await h.emitNativeEvent(tester, {
          'event': 'failed',
          'inPipWindow': false,
          'positionMs': 30000,
          'authError': true,
        });
        await tester.pump();
        await tester.pump();
        expect(hlsFactory.created, hasLength(2));
        final replacement = hlsFactory.created.last;
        expect(replacement.uri.path, contains('synthetic-ticket-2'));
        expect(replacement.isInitialized, isFalse);

        await h.emitNativeEvent(tester, {
          'event': 'failed',
          'inPipWindow': false,
          'positionMs': 40000,
          'authError': false,
        });
        await h.emitNativeEvent(tester, {
          'event': 'stopped',
          'inPipWindow': false,
          'positionMs': 40000,
          'isPlaying': true,
        });
        await tester.pump();
        replacement.initGate!.complete();
        await tester.pump();
        await tester.pump();

        expect(replacement.isInitialized, isTrue);
        expect(replacement.seeks, isEmpty);
        expect(replacement.playCount, 0);
        expect(find.text('Could not play this recording.'), findsOneWidget);
      },
    );

    testWidgets(
      'seeking back in iOS PiP while the next recording window loads keeps the current window',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        final hlsFactory = h.hlsFactory;
        final calls = h.calls;

        // Enter recorded HLS playback.
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(hlsFactory.created, hasLength(1));
        final player = hlsFactory.created.first
          ..totalDuration = const Duration(minutes: 10);
        expect(player.isPlaying, isTrue);

        // Start iOS PiP (floating native overlay, inPipWindow: false).
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        // Dart video_player pauses while native AVPlayer drives iOS PiP.
        expect(player.isPlaying, isFalse);
        final playsBeforeRestore = player.playCount;

        final gate = Completer<void>();
        h.playbackGate = gate;
        await h.emitNativeEvent(tester, {
          'event': 'ended',
          'inPipWindow': false,
          'positionMs': const Duration(minutes: 10).inMilliseconds,
          'isPlaying': false,
        });
        await tester.pump();
        expect(h.playbackRequests, 2);
        await h.emitNativeEvent(tester, {
          'event': 'progress',
          'inPipWindow': false,
          'positionMs': const Duration(minutes: 9).inMilliseconds,
          'isPlaying': true,
        });
        h.playbackGate = null;
        gate.complete();
        await tester.pump();
        await tester.pump();

        expect(hlsFactory.created, hasLength(1));
        expect(
          calls
              .where((c) => c.method == 'updatePiPState')
              .map((c) => (c.arguments as Map)['playlistUrl'].toString()),
          everyElement(isNot(contains('synthetic-ticket-2'))),
        );

        // Paused after the backward seek, restoring keeps the window paused.
        await h.emitNativeEvent(tester, {
          'event': 'restored',
          'inPipWindow': false,
          'positionMs': const Duration(minutes: 9, seconds: 5).inMilliseconds,
          'isPlaying': false,
          'playIntent': false,
        });
        await tester.pump();
        await tester.pump();
        expect(hlsFactory.created, [same(player)]);
        expect(player.disposed, isFalse);
        expect(player.seeks.last, const Duration(minutes: 9, seconds: 5));
        expect(player.isPlaying, isFalse);
        expect(player.playCount, playsBeforeRestore);
      },
    );

    testWidgets(
      'selecting a recording during iOS PiP does not hand the previous recording position or pause to the new selection',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        final hlsFactory = h.hlsFactory;

        // Enter recorded HLS playback.
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(hlsFactory.created, hasLength(1));
        final player = hlsFactory.created.first;
        expect(player.isPlaying, isTrue);

        // Start iOS PiP (floating native overlay, inPipWindow: false).
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        // Dart video_player pauses while native AVPlayer drives iOS PiP.
        expect(player.isPlaying, isFalse);

        hlsFactory.holdInitialization = true;
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(hlsFactory.created, hasLength(2));
        final selected = hlsFactory.created.last;
        expect(selected.isInitialized, isFalse);

        await h.emitNativeEvent(tester, {
          'event': 'stopped',
          'inPipWindow': false,
          'positionMs': 140000,
          'isPlaying': true,
        });
        selected.initGate!.complete();
        await tester.pump();
        await tester.pump();
        expect(selected.isInitialized, isTrue);
        expect(selected.seeks, isEmpty);
        expect(selected.isPlaying, isTrue);
      },
    );

    testWidgets(
      'the fullscreen scrubber follows native iOS PiP progress instead of the paused inline player',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = h.hlsFactory.created.single;
        expect(player.position, const Duration(seconds: 15));

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_fullscreen_button')),
        );
        tester.view.physicalSize = const Size(480, 844);
        await tester.pumpAndSettle();
        expect(find.byType(CameraFullscreenPage), findsOneWidget);
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_fullscreen_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        await h.emitNativeEvent(tester, {
          'event': 'progress',
          'inPipWindow': false,
          'positionMs': const Duration(seconds: 95).inMilliseconds,
          'isPlaying': true,
        });
        await tester.pump(const Duration(seconds: 1));

        expect(player.position, const Duration(seconds: 15));
        final scrubber = find.descendant(
          of: find.byType(CameraFullscreenPage),
          matching: find.byType(CameraPlaybackScrubber),
        );
        expect(
          tester.widget<CameraPlaybackScrubber>(scrubber).position,
          const Duration(seconds: 95),
        );
      },
    );

    testWidgets(
      'a drag across the scrubber seeks only to the in-flight and final positions',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = h.hlsFactory.created.single;

        final gate = player.seekGate = Completer<void>();
        void dragTo(int seconds) => tester
            .widget<CameraPlaybackScrubber>(find.byType(CameraPlaybackScrubber))
            .onSeek(Duration(seconds: seconds));
        dragTo(20);
        await tester.pump();
        player.seekGate = null;
        for (var second = 21; second < 50; second++) {
          dragTo(second);
          await tester.pump();
        }
        gate.complete();
        await tester.pump();
        await tester.pump();
        await tester.pump();

        expect(player.seekRequests, [
          const Duration(seconds: 20),
          const Duration(seconds: 49),
        ]);
        expect(player.position, const Duration(seconds: 49));
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        final enter = h.calls.singleWhere((c) => c.method == 'enterPiP');
        expect((enter.arguments as Map)['positionMs'], 49000);
      },
    );

    testWidgets(
      'unmuted live audio is muted when iOS PiP restores into App Lock and stays under operator control after unlock',
      (tester) async {
        var locked = false;
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
          isAppLocked: () => locked,
        );
        final peer = h.peerFactory.created.single;
        peer.onConnectionState?.call('connected');
        peer.onFirstFrame?.call();
        peer.onAudioTrack?.call();
        await tester.pump();

        final audioToggle = find.byKey(
          const ValueKey<String>('camera_audio_toggle_button'),
        );
        await tester.tap(audioToggle);
        await tester.pump();
        expect(peer.audioMuted, isFalse);

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        expect(peer.audioMuted, isFalse);

        locked = true;
        await h.emitNativeEvent(tester, {'event': 'restored'});
        await tester.pump();
        expect(peer.disposed, isFalse);
        expect(peer.audioMuted, isTrue);

        locked = false;
        await tester.tap(audioToggle);
        await tester.pump();
        expect(peer.audioMuted, isFalse);
      },
    );

    testWidgets(
      'iOS PiP shows native playback position and state while the inline player stays paused',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = h.hlsFactory.created.single;
        player.currentPosition = const Duration(seconds: 15);
        player.onStateChanged!();
        await tester.pump();

        Duration shownTime() {
          final text = tester
              .widgetList<Text>(find.byType(Text))
              .map((t) => t.data ?? '')
              .firstWhere((t) => t.startsWith('Recorded today, '));
          final parts = text.split(', ').last.split(':').map(int.parse);
          final hms = parts.toList();
          return Duration(hours: hms[0], minutes: hms[1], seconds: hms[2]);
        }

        bool transportPlaying() => tester
            .widget<CameraRecordedTransportBar>(
              find.byType(CameraRecordedTransportBar),
            )
            .isPlaying;

        final nativePipIndicator = find.byKey(
          const ValueKey<String>('camera_native_pip_indicator'),
        );
        final inlineVideo = find.byKey(const ValueKey('pip_fake_hls'));
        expect(inlineVideo, findsOneWidget);
        expect(nativePipIndicator, findsNothing);

        final startTime = shownTime();
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        expect(player.isPlaying, isFalse);
        await tester.pump();
        expect(nativePipIndicator, findsOneWidget);
        expect(inlineVideo, findsNothing);

        await h.emitNativeEvent(tester, {
          'event': 'progress',
          'inPipWindow': false,
          'positionMs': const Duration(seconds: 95).inMilliseconds,
          'isPlaying': true,
        });
        await tester.pump();
        expect(shownTime() - startTime, const Duration(seconds: 80));
        expect(
          tester
              .widget<CameraPlaybackScrubber>(
                find.byType(CameraPlaybackScrubber),
              )
              .position,
          const Duration(seconds: 95),
        );
        expect(transportPlaying(), isTrue);
        expect(find.text('Playing in Picture-in-Picture'), findsOneWidget);

        await h.emitNativeEvent(tester, {
          'event': 'progress',
          'inPipWindow': false,
          'positionMs': const Duration(seconds: 96).inMilliseconds,
          'isPlaying': false,
        });
        await tester.pump();
        expect(shownTime() - startTime, const Duration(seconds: 81));
        expect(transportPlaying(), isFalse);
        expect(find.text('Paused in Picture-in-Picture'), findsOneWidget);
        expect(find.text('Playing in Picture-in-Picture'), findsNothing);

        await h.emitNativeEvent(tester, {
          'event': 'restored',
          'inPipWindow': false,
          'positionMs': const Duration(seconds: 96).inMilliseconds,
          'isPlaying': false,
          'playIntent': false,
        });
        await tester.pump();
        await tester.pump();
        expect(nativePipIndicator, findsNothing);
        expect(inlineVideo, findsOneWidget);
        expect(h.hlsFactory.created, [same(player)]);
        expect(player.seeks.last, const Duration(seconds: 96));
        expect(player.isPlaying, isFalse);
        expect(transportPlaying(), isFalse);
      },
    );

    testWidgets(
      'a failed iOS PiP entry does not hold the next recording window paused',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        final hlsFactory = h.hlsFactory;
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = hlsFactory.created.single;
        expect(player.isPlaying, isTrue);

        final pipButton = find.byKey(
          const ValueKey<String>('camera_pip_button'),
        );
        await tester.tap(pipButton);
        await tester.pump();
        expect(h.pipController.phase, CameraPipPhase.entering);
        expect(pipButton, findsNothing);

        // AVKit never starts PiP and native reports the attempt as stopped.
        await h.emitNativeEvent(tester, {'event': 'stopped'});
        await tester.pump();
        expect(player.isPlaying, isTrue);

        hlsFactory.holdInitialization = true;
        player
          ..totalDuration = const Duration(minutes: 10)
          ..currentPosition = const Duration(minutes: 10)
          ..playing = false;
        player.onStateChanged!();
        await tester.pump();
        await tester.pump();
        expect(hlsFactory.created, hasLength(2));
        final nextPlayer = hlsFactory.created.last;
        nextPlayer.initGate!.complete();
        await tester.pump();
        await tester.pump();
        expect(nextPlayer.isInitialized, isTrue);
        expect(nextPlayer.isPlaying, isTrue);
      },
    );

    testWidgets(
      'Android in-window PiP keeps recorded playback across window rollover and a dismissed PiP never restarts a background player',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.android,
        );
        final hlsFactory = h.hlsFactory;
        final calls = h.calls;
        final pipController = h.pipController;

        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(calls.where((c) => c.method == 'isSupported'), isEmpty);
        final player = hlsFactory.created.single;
        expect(player.isPlaying, isTrue);

        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': true,
        });
        _dispatchBackgroundLifecycle(tester);
        await tester.pump();
        expect(player.isPlaying, isTrue);

        // Dart playback reaches the end of the 10-minute window before the
        // next window was prefetched: the single end-of-media callback fetches
        // and then promotes it, and the replacement initializes slowly.
        hlsFactory.holdInitialization = true;
        player
          ..totalDuration = const Duration(minutes: 10)
          ..currentPosition = const Duration(minutes: 10)
          ..playing = false;
        player.onStateChanged!();
        await tester.pump();
        await tester.pump();
        expect(h.playbackRequests, 2);
        expect(hlsFactory.created, hasLength(2));
        final nextPlayer = hlsFactory.created.last;
        expect(nextPlayer.isInitialized, isFalse);
        expect(calls.where((c) => c.method == 'exitPiP'), isEmpty);
        expect(pipController.isPipActive, isTrue);

        // The PiP window is dismissed while the app stays in the background,
        // before the replacement finishes initializing.
        await h.emitNativeEvent(tester, {'event': 'stopped'});
        nextPlayer.initGate!.complete();
        await tester.pump();
        await tester.pump();
        expect(nextPlayer.isInitialized, isTrue);
        expect(nextPlayer.isPlaying, isFalse);

        // Reopening the app keeps the dismissed recording paused.
        _dispatchForegroundLifecycle(tester);
        await tester.pump();
        await tester.pump();
        expect(nextPlayer.isPlaying, isFalse);
        expect(nextPlayer.playCount, 0);
      },
    );

    testWidgets(
      'seeking back while the next recording window loads keeps the current window',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.android,
        );
        final hlsFactory = h.hlsFactory;

        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = hlsFactory.created.single;
        expect(player.isPlaying, isTrue);

        // Playback reaches the end of the window while the next window is
        // still loading, and the operator seeks back before it arrives.
        final gate = Completer<void>();
        h.playbackGate = gate;
        player
          ..totalDuration = const Duration(minutes: 10)
          ..currentPosition = const Duration(minutes: 10)
          ..playing = false;
        player.onStateChanged!();
        await tester.pump();
        expect(h.playbackRequests, 2);
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_back_10_button')),
        );
        await tester.pump();
        h.playbackGate = null;
        gate.complete();
        await tester.pump();
        await tester.pump();

        expect(hlsFactory.created, hasLength(1));
        expect(player.disposed, isFalse);
        expect(player.position, const Duration(minutes: 9, seconds: 50));
      },
    );

    testWidgets(
      'restoring Android in-window PiP while the next window initializes keeps recorded playback running',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.android,
        );
        final hlsFactory = h.hlsFactory;
        final calls = h.calls;
        final pipController = h.pipController;

        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = hlsFactory.created.single;
        expect(player.isPlaying, isTrue);

        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': true,
        });
        _dispatchBackgroundLifecycle(tester);
        await tester.pump();
        expect(player.isPlaying, isTrue);

        // Dart playback reaches the end of the 10-minute window before the
        // next window was prefetched: the single end-of-media callback fetches
        // and then promotes it, and the replacement initializes slowly.
        hlsFactory.holdInitialization = true;
        player
          ..totalDuration = const Duration(minutes: 10)
          ..currentPosition = const Duration(minutes: 10)
          ..playing = false;
        player.onStateChanged!();
        await tester.pump();
        await tester.pump();
        expect(h.playbackRequests, 2);
        expect(hlsFactory.created, hasLength(2));
        final nextPlayer = hlsFactory.created.last;
        expect(nextPlayer.isInitialized, isFalse);
        expect(calls.where((c) => c.method == 'exitPiP'), isEmpty);
        expect(pipController.isPipActive, isTrue);

        await h.emitNativeEvent(tester, {'event': 'restored'});
        _dispatchForegroundLifecycle(tester);
        nextPlayer.initGate!.complete();
        await tester.pump();
        await tester.pump();
        expect(nextPlayer.isInitialized, isTrue);
        expect(nextPlayer.isPlaying, isTrue);
      },
    );

    testWidgets(
      'an Android replacement player that finishes initializing between PiP restore and resume starts playing on resume',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.android,
        );
        final hlsFactory = h.hlsFactory;
        final calls = h.calls;
        final pipController = h.pipController;

        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = hlsFactory.created.single;
        expect(player.isPlaying, isTrue);

        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': true,
        });
        _dispatchBackgroundLifecycle(tester);
        await tester.pump();
        expect(player.isPlaying, isTrue);

        // Dart playback reaches the end of the 10-minute window before the
        // next window was prefetched: the single end-of-media callback fetches
        // and then promotes it, and the replacement initializes slowly.
        hlsFactory.holdInitialization = true;
        player
          ..totalDuration = const Duration(minutes: 10)
          ..currentPosition = const Duration(minutes: 10)
          ..playing = false;
        player.onStateChanged!();
        await tester.pump();
        await tester.pump();
        expect(h.playbackRequests, 2);
        expect(hlsFactory.created, hasLength(2));
        final nextPlayer = hlsFactory.created.last;
        expect(nextPlayer.isInitialized, isFalse);
        expect(calls.where((c) => c.method == 'exitPiP'), isEmpty);
        expect(pipController.isPipActive, isTrue);

        await h.emitNativeEvent(tester, {'event': 'restored'});
        nextPlayer.initGate!.complete();
        await tester.pump();
        await tester.pump();
        expect(nextPlayer.isInitialized, isTrue);
        expect(nextPlayer.isPlaying, isFalse);

        _dispatchForegroundLifecycle(tester);
        await tester.pump();
        await tester.pump();
        expect(nextPlayer.isInitialized, isTrue);
        expect(nextPlayer.isPlaying, isTrue);
      },
    );

    testWidgets(
      'disposing CameraDetailScreen while PiP is active exits PiP and restores background AppLock',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final peerFactory = _PipFakePeerFactory();
        final hlsFactory = _PipFakeHlsFactory();
        final calls = <MethodCall>[];

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              const MethodChannel(MethodChannelCameraPipBridge.channelName),
              (call) async {
                calls.add(call);
                if (call.method == 'isSupported') return true;
                if (call.method == 'enterPiP') return true;
                return null;
              },
            );
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(
                const MethodChannel(MethodChannelCameraPipBridge.channelName),
                null,
              );
        });

        final httpClient = _FakeHttpClient((req) {
          final path = req.uri.path;
          if (path == '/.well-known/serviceradar/mobile') {
            return _json(200, {
              'product': 'serviceradar',
              'api_level': 1,
              'oauth': {
                'authorization_path': '/oauth/authorize',
                'token_path': '/oauth/token',
                'revocation_path': '/oauth/revoke',
                'client_id': 'serviceradar-mobile',
                'redirect_uri': 'com.serviceradar.mobile:/oauth/callback',
                'scope': 'mobile',
              },
              'sign_in': {'available': true},
            });
          }
          if (path == '/api/mobile/v1/bootstrap') {
            return _json(200, {
              'api_level': 1,
              'user': {
                'id': 'user-synthetic-1',
                'display_name': 'Example Operator',
                'email': 'operator@example.com',
                'role': 'admin',
              },
              'permissions': ['cameras.view'],
              'features': [
                {'id': 'cameras', 'available': true},
                {'id': 'camera_live_view', 'available': true},
              ],
            });
          }
          if (path == '/api/query') {
            return _json(200, {'results': [], 'pagination': {}});
          }
          if (path == '/api/cameras/$_camId/snapshot' ||
              path.startsWith('/api/cameras/$_camId/timeline/thumbnails/')) {
            return _png(_fixedNow);
          }
          if (path == '/api/camera-relay-sessions' && req.method == 'POST') {
            return _json(200, {
              'data': {
                'id': _relayId,
                'camera_source_id': _camId,
                'status': 'active',
                'playback_state': 'ready',
                'webrtc_enabled': true,
                'ice_servers': [],
              },
            });
          }
          if (path == '/api/camera-relay-sessions/$_relayId/webrtc/session' &&
              req.method == 'POST') {
            return _json(200, {
              'data': {
                'relay_session_id': _relayId,
                'viewer_session_id': _viewerId,
                'offer_sdp': 'v=0\r\ns=synthetic-offer\r\n',
                'ice_servers': [],
                'remote_ice_candidates': [],
                'ice_gathering_state': 'complete',
              },
            });
          }
          if (path.endsWith('/answer')) {
            return _json(200, {
              'data': {
                'relay_session_id': _relayId,
                'viewer_session_id': _viewerId,
                'remote_ice_candidates': [],
                'ice_gathering_state': 'complete',
              },
            });
          }
          if (path == '/api/cameras/$_camId/timeline') {
            return _json(200, {
              'data': {
                'camera_source_id': _camId,
                'from_us': _fixedNow
                    .subtract(const Duration(hours: 2))
                    .microsecondsSinceEpoch,
                'to_us': _fixedNow.microsecondsSinceEpoch,
                'blocks': [],
                'gaps': [],
                'buckets': [],
              },
            });
          }
          return _json(200, {'ok': true});
        });

        final store = await _seededStore(lockTimeoutSeconds: 0);
        final clock = FakeClock(_fixedNow);
        final container = ProviderContainer(
          overrides: [
            secureKeyValueStoreProvider.overrideWithValue(store),
            mobileHttpClientProvider.overrideWithValue(httpClient),
            deviceAuthProvider.overrideWithValue(const _FakeDeviceAuth()),
            clockProvider.overrideWithValue(clock),
          ],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: const ServiceRadarRouterView(),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(
          find.byKey(const ValueKey<String>('app_lock_unlock_button')),
        );
        await tester.pumpAndSettle();

        final api = CameraApi(
          api: ServiceRadarApi(httpClient: httpClient, now: clock.now),
          httpClient: httpClient,
          baseUri: _baseUri,
          auth: _FakeAuth(),
          now: clock.now,
        );
        final queue = CameraSnapshotQueue(api: api, now: clock.now);
        addTearDown(queue.dispose);

        final router = container.read(appRouterProvider);
        final nav = Navigator.of(
          router.routerDelegate.navigatorKey.currentContext!,
        );
        unawaited(
          nav.push(
            MaterialPageRoute<void>(
              builder: (_) => CameraDetailScreen(
                camera: _makeCamera(),
                api: api,
                snapshotQueue: queue,
                baseUri: _baseUri,
                bootstrap: _makeBootstrap(),
                liveRegistry: CameraLiveSessionRegistry(),
                peerFactory: peerFactory,
                hlsPlayerFactory: hlsFactory,
                pipController: container.read(cameraPipControllerProvider),
                isMeteredNetwork: () => false,
                now: _fixedNow,
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        peerFactory.created.first.onConnectionState?.call('connected');
        peerFactory.created.first.onFirstFrame?.call();
        await tester.pump(const Duration(seconds: 1));

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await _emitNativePipEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        expect(container.read(cameraPipControllerProvider).isPipActive, isTrue);

        // Pop CameraDetailScreen (simulating navigation away or sign-out while
        // native PiP is active).
        nav.pop();
        await tester.pumpAndSettle();

        // Active PiP must be exited when the owning camera screen disposes so
        // native iOS AVPlayer/WebRTC PiP does not outlive the screen and
        // AppLock is re-armed for subsequent background transitions.
        expect(
          calls.where((c) => c.method == 'exitPiP'),
          hasLength(1),
          reason: 'Disposing CameraDetailScreen while PiP is active must invoke exitPiP.',
        );

        // Even before native finishes emitting stopped, AppLock must not stay
        // suppressed after leaving CameraDetailScreen.
        for (final state in const [
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.paused,
          AppLifecycleState.hidden,
          AppLifecycleState.inactive,
          AppLifecycleState.resumed,
        ]) {
          tester.binding.handleAppLifecycleStateChanged(state);
        }
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey<String>('app_lock_screen')),
          findsOneWidget,
        );
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );

    testWidgets(
      'WebRTC stream ending as liveOff mid-PiP exits active PiP cleanly',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        var relayOpenCount = 0;
        final peerFactory = _PipFakePeerFactory();
        final hlsFactory = _PipFakeHlsFactory();
        final calls = <MethodCall>[];

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              const MethodChannel(MethodChannelCameraPipBridge.channelName),
              (call) async {
                calls.add(call);
                if (call.method == 'isSupported') return true;
                if (call.method == 'enterPiP') return true;
                return null;
              },
            );
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(
                const MethodChannel(MethodChannelCameraPipBridge.channelName),
                null,
              );
        });

        final httpClient = _FakeHttpClient((req) {
          final path = req.uri.path;
          if (path == '/api/cameras/$_camId/snapshot' ||
              path.startsWith('/api/cameras/$_camId/timeline/thumbnails/')) {
            return _png(_fixedNow);
          }
          if (path == '/api/camera-relay-sessions' && req.method == 'POST') {
            relayOpenCount++;
            return _json(200, {
              'data': {
                'id': _relayId,
                'camera_source_id': _camId,
                'status': relayOpenCount == 1 ? 'active' : 'closed',
                'playback_state': relayOpenCount == 1 ? 'ready' : 'closed',
                'webrtc_enabled': relayOpenCount == 1,
                'ice_servers': [],
              },
            });
          }
          if (path == '/api/camera-relay-sessions/$_relayId/webrtc/session' &&
              req.method == 'POST') {
            return _json(200, {
              'data': {
                'relay_session_id': _relayId,
                'viewer_session_id': _viewerId,
                'offer_sdp': 'v=0\r\ns=synthetic-offer\r\n',
                'ice_servers': [],
                'remote_ice_candidates': [],
                'ice_gathering_state': 'complete',
              },
            });
          }
          if (path.endsWith('/answer')) {
            return _json(200, {
              'data': {
                'relay_session_id': _relayId,
                'viewer_session_id': _viewerId,
                'remote_ice_candidates': [],
                'ice_gathering_state': 'complete',
              },
            });
          }
          if (path == '/api/cameras/$_camId/timeline') {
            return _json(200, {
              'data': {
                'camera_source_id': _camId,
                'from_us': _fixedNow
                    .subtract(const Duration(hours: 2))
                    .microsecondsSinceEpoch,
                'to_us': _fixedNow.microsecondsSinceEpoch,
                'blocks': [],
                'gaps': [],
                'buckets': [],
              },
            });
          }
          return _json(200, {'ok': true});
        });

        final api = CameraApi(
          api: ServiceRadarApi(httpClient: httpClient, now: () => _fixedNow),
          httpClient: httpClient,
          baseUri: _baseUri,
          auth: _FakeAuth(),
          now: () => _fixedNow,
        );
        final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
        addTearDown(queue.dispose);
        final pipController = CameraPipController();
        addTearDown(pipController.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildShiftTheme(Brightness.light, TargetPlatform.iOS),
            home: CameraDetailScreen(
              camera: _makeCamera(),
              api: api,
              snapshotQueue: queue,
              baseUri: _baseUri,
              bootstrap: _makeBootstrap(),
              liveRegistry: CameraLiveSessionRegistry(),
              peerFactory: peerFactory,
              hlsPlayerFactory: hlsFactory,
              pipController: pipController,
              isMeteredNetwork: () => false,
              now: _fixedNow,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        peerFactory.created.first.onConnectionState?.call('connected');
        peerFactory.created.first.onFirstFrame?.call();
        await tester.pump();

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await _emitNativePipEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        expect(pipController.isPipActive, isTrue);

        // Simulate WebRTC connection dropping mid-PiP and the server
        // reporting live view turned off on reconnect.
        peerFactory.created.first.onConnectionState?.call('closed');
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));

        expect(find.text('Live off'), findsOneWidget);
        expect(
          calls.where((c) => c.method == 'exitPiP'),
          hasLength(1),
          reason: 'When live WebRTC transitions to liveOff mid-PiP, active PiP must exit.',
        );
      },
    );

    testWidgets(
      'a native PiP restore that still reports the previous window never seeks the replacement window to that offset',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );

        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        final firstPlaylist =
            (h.calls.lastWhere((c) => c.method == 'enterPiP').arguments
                    as Map)['playlistUrl']
                as String;
        expect(firstPlaylist, contains('synthetic-ticket-1'));
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        _dispatchBackgroundLifecycle(tester);
        await tester.pump();

        await h.emitNativeEvent(tester, {
          'event': 'progress',
          'inPipWindow': false,
          'playlistUrl': firstPlaylist,
          'positionMs': const Duration(minutes: 9, seconds: 30).inMilliseconds,
          'isPlaying': true,
        });
        await tester.pump();
        expect(h.playbackRequests, 2);

        // AVPlayer reports its zero rate at the end of the item before the
        // end callback; the operator never paused.
        await h.emitNativeEvent(tester, {
          'event': 'progress',
          'inPipWindow': false,
          'playlistUrl': firstPlaylist,
          'positionMs': const Duration(minutes: 10).inMilliseconds,
          'isPlaying': false,
          'playIntent': true,
        });
        await tester.pump();

        // The first native item ends and the prefetched window becomes the
        // active recording before AVPlayer has switched items.
        await h.emitNativeEvent(tester, {
          'event': 'ended',
          'inPipWindow': false,
          'playlistUrl': firstPlaylist,
          'positionMs': const Duration(minutes: 10).inMilliseconds,
          'isPlaying': false,
        });
        await tester.pump();
        final update = h.calls.lastWhere((c) => c.method == 'updatePiPState');
        expect(
          (update.arguments as Map)['playlistUrl'],
          contains('synthetic-ticket-2'),
        );

        // Late events from the old item neither advance nor fail the
        // replacement window.
        await h.emitNativeEvent(tester, {
          'event': 'progress',
          'inPipWindow': false,
          'playlistUrl': firstPlaylist,
          'positionMs': const Duration(minutes: 9, seconds: 59).inMilliseconds,
          'isPlaying': true,
        });
        await h.emitNativeEvent(tester, {
          'event': 'failed',
          'inPipWindow': false,
          'playlistUrl': firstPlaylist,
          'positionMs': const Duration(minutes: 10).inMilliseconds,
          'authError': true,
        });
        await tester.pump();
        expect(h.playbackRequests, 2);

        // The operator restores before AVPlayer processed the replacement:
        // the old item's end position and paused state do not apply to the
        // new window, which keeps the operator's last play intent.
        await h.emitNativeEvent(tester, {
          'event': 'restored',
          'inPipWindow': false,
          'playlistUrl': firstPlaylist,
          'positionMs': const Duration(minutes: 10).inMilliseconds,
          'isPlaying': false,
        });
        _dispatchForegroundLifecycle(tester);
        await tester.pump();
        await tester.pump();

        final replacement = h.hlsFactory.created.last;
        expect(replacement.uri.path, contains('synthetic-ticket-2'));
        expect(replacement.seeks, [Duration.zero]);
        expect(replacement.isPlaying, isTrue);
        expect(h.playbackRequests, 2);
      },
    );

    testWidgets(
      'selecting an event clip after a recording exhausted its renewals still renews the clip ticket',
      (tester) async {
        final clipStart = _fixedNow.subtract(const Duration(minutes: 10));
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.android,
          clips: [
            {
              'id': 'clip-synthetic-1',
              'category': 'person',
              'smart_type': 'smart',
              'start_us': clipStart.microsecondsSinceEpoch,
              'end_us': clipStart
                  .add(const Duration(seconds: 6))
                  .microsecondsSinceEpoch,
              'peak_ts_us': clipStart
                  .add(const Duration(seconds: 2))
                  .microsecondsSinceEpoch,
              'visual_frame_id': 'frame-synthetic-1',
              'confidence': 0.9,
              'bbox': [0.1, 0.2, 0.4, 0.8],
            },
          ],
        );

        Future<void> expireLatestTicket() async {
          final player = h.hlsFactory.created.last..ticketExpired = true;
          player.onStateChanged?.call();
          await tester.pump();
          await tester.pump();
        }

        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(h.playbackRequests, 1);

        // Two renewals without playback progress exhaust the budget; the
        // third expiry marks the recording failed without another request.
        await expireLatestTicket();
        expect(h.playbackRequests, 2);
        await expireLatestTicket();
        expect(h.playbackRequests, 3);
        await expireLatestTicket();
        expect(h.playbackRequests, 3);

        // Selecting a clip starts a new recording with its own renewal
        // budget.
        await tester.tap(
          find.byKey(const ValueKey('camera_recordings_tab_detections')),
        );
        await tester.pump();
        final clipCard = find.byKey(
          const ValueKey<String>('camera_event_clip_clip-synthetic-1'),
        );
        await tester.ensureVisible(clipCard);
        await tester.pump();
        await tester.tap(clipCard);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(h.playbackRequests, 4);

        await expireLatestTicket();
        expect(h.playbackRequests, 5);
      },
    );

    testWidgets(
      'fullscreen live view enters iOS PiP from its HUD and offers it again after restore',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        final peer = h.peerFactory.created.single;
        peer.onConnectionState?.call('connected');
        peer.onFirstFrame?.call();
        await tester.pump();

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_fullscreen_button')),
        );
        await tester.pumpAndSettle();
        final fullscreenPip = find.byKey(
          const ValueKey<String>('camera_fullscreen_pip_button'),
        );
        expect(fullscreenPip, findsOneWidget);

        await tester.tap(fullscreenPip);
        await tester.pump();
        final enter = h.calls.lastWhere((c) => c.method == 'enterPiP');
        expect((enter.arguments as Map)['mode'], 'webrtc');
        expect((enter.arguments as Map)['textureId'], peer.videoTextureId);

        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        expect(h.pipController.isPipActive, isTrue);
        expect(fullscreenPip, findsNothing);
        expect(find.byType(CameraFullscreenPage), findsOneWidget);
        final indicator = find.byKey(
          const ValueKey<String>('camera_native_pip_indicator'),
        );
        expect(indicator, findsOneWidget);
        expect(
          find.descendant(
            of: indicator,
            matching: find.text('Playing in Picture-in-Picture'),
          ),
          findsOneWidget,
        );

        await h.emitNativeEvent(tester, {'event': 'restored'});
        await tester.pump();
        expect(h.pipController.isPipActive, isFalse);
        expect(find.byType(CameraFullscreenPage), findsOneWidget);
        expect(fullscreenPip, findsOneWidget);
        expect(indicator, findsNothing);
        expect(peer.disposed, isFalse);
      },
    );

    testWidgets(
      'fullscreen live view shrinks to the bare video in the Android PiP window and restores its HUD',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.android,
        );
        final peer = h.peerFactory.created.single;
        peer.onConnectionState?.call('connected');
        peer.onFirstFrame?.call();
        await tester.pump();

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_fullscreen_button')),
        );
        await tester.pumpAndSettle();
        final qualityPill = find.byKey(
          const ValueKey<String>('camera_fullscreen_quality_pill'),
        );
        expect(qualityPill, findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('camera_fullscreen_pip_button')),
          findsNothing,
        );

        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': true,
        });
        await tester.pump();
        expect(find.byType(CameraFullscreenPage), findsOneWidget);
        expect(qualityPill, findsNothing);
        expect(find.byKey(const ValueKey('pip_fake_webrtc')), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('camera_native_pip_indicator')),
          findsNothing,
        );

        await h.emitNativeEvent(tester, {'event': 'restored'});
        await tester.pump();
        expect(find.byType(CameraFullscreenPage), findsOneWidget);
        expect(qualityPill, findsOneWidget);
        expect(peer.disposed, isFalse);
      },
    );

    testWidgets(
      'the detection count follows native iOS PiP playback rather than the paused inline player',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
          overlayDetectionOffset: const Duration(seconds: 95),
        );
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('Boxes'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        await h.emitNativeEvent(tester, {
          'event': 'progress',
          'inPipWindow': false,
          'positionMs': 95000,
          'isPlaying': true,
        });
        await tester.pump();
        expect(find.text('Boxes (1)'), findsOneWidget);
      },
    );

    testWidgets(
      'restoring Android PiP into a locked app pauses inline HLS and resumes it on unlock',
      (tester) async {
        final appLock = AppLockController(
          authProvider: const _FakeDeviceAuth(),
          initialTimeoutSeconds: 0,
        );
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.android,
          isAppLocked: () => appLock.isLocked,
          waitUntilUnlocked: appLock.waitUntilUnlocked,
        );
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = h.hlsFactory.created.single;
        expect(player.isPlaying, isTrue);

        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': true,
        });
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        await tester.pump();
        expect(player.isPlaying, isTrue);

        // App Lock engages as the PiP window expands back into the app.
        appLock.lock();
        await h.emitNativeEvent(tester, {'event': 'restored'});
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
        expect(player.isPlaying, isFalse);

        expect(await appLock.unlock(), isTrue);
        await tester.pump();
        await tester.pump();
        expect(player.isPlaying, isTrue);
        expect(h.hlsFactory.created, hasLength(1));
      },
    );

    testWidgets(
      'an initial semantic search hit plays its recording without live video and survives an iOS PiP round trip',
      (tester) async {
        final clipStart = _fixedNow.subtract(const Duration(minutes: 10));
        final hit = CameraSemanticSearchHit(
          cameraSourceId: _camId,
          cameraDisplayName: 'North gate',
          visualFrameId: 'frame-synthetic-hit',
          clipStartUs: clipStart.microsecondsSinceEpoch,
          clipEndUs: clipStart
              .add(const Duration(seconds: 6))
              .microsecondsSinceEpoch,
          bestTimelineTsUs: clipStart
              .add(const Duration(seconds: 1))
              .microsecondsSinceEpoch,
          score: 0.9,
          objectClass: 'person',
          bbox: const CameraBbox(x1: 0.1, y1: 0.2, x2: 0.4, y2: 0.8),
        );
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
          initialSearchHit: hit,
        );

        // The hit opens recorded playback (2s pre-roll) and never opens a
        // live relay.
        expect(h.relayOpens, 0);
        expect(h.peerFactory.created, isEmpty);
        expect(h.playbackRequests, 1);
        expect(
          h.playbackBodies.single['from_us'],
          clipStart.subtract(const Duration(seconds: 2)).microsecondsSinceEpoch,
        );
        final player = h.hlsFactory.created.single;
        expect(player.isPlaying, isTrue);

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        final enter = h.calls.lastWhere((c) => c.method == 'enterPiP');
        expect((enter.arguments as Map)['mode'], 'hls');
        expect((enter.arguments as Map)['playlistUrl'], player.uri.toString());
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        expect(player.isPlaying, isFalse);

        // Restoring 3s in lands inside the hit's clip: the inline player
        // resumes there and the hit's detection box is drawn again.
        await h.emitNativeEvent(tester, {
          'event': 'restored',
          'inPipWindow': false,
          'positionMs': 3000,
          'isPlaying': true,
        });
        await tester.pump();
        await tester.pump();
        expect(player.seeks.last, const Duration(seconds: 3));
        expect(player.isPlaying, isTrue);
        expect(h.relayOpens, 0);
        expect(
          find.byKey(const ValueKey<String>('camera_detection_overlay')),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'iOS PiP entry waits for an outstanding inline seek and starts at its target',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = h.hlsFactory.created.single;
        expect(player.position, const Duration(seconds: 15));
        final seekGate = Completer<void>();
        player.seekGate = seekGate;

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_forward_10_button')),
        );
        await tester.pump();
        final pipButton = find.byKey(
          const ValueKey<String>('camera_pip_button'),
        );
        if (pipButton.evaluate().isNotEmpty) {
          await tester.tap(pipButton, warnIfMissed: false);
          await tester.pump();
        }
        expect(h.calls.where((c) => c.method == 'enterPiP'), isEmpty);

        seekGate.complete();
        await tester.pump();
        await tester.pump();
        expect(player.position, const Duration(seconds: 25));
        await tester.tap(pipButton);
        await tester.pump();
        final enter = h.calls.singleWhere((c) => c.method == 'enterPiP');
        expect((enter.arguments as Map)['positionMs'], 25000);
      },
    );

    testWidgets(
      'iOS PiP entry waits for every overlapping inline seek and starts at the last target',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = h.hlsFactory.created.single;
        expect(player.position, const Duration(seconds: 15));

        final forwardGate = player.seekGate = Completer<void>();
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_forward_10_button')),
        );
        await tester.pump();
        final backGate = player.seekGate = Completer<void>();
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_back_10_button')),
        );
        await tester.pump();
        expect(player.seekRequests, [const Duration(seconds: 25)]);

        forwardGate.complete();
        await tester.pump();
        await tester.pump();
        expect(player.seekRequests, [
          const Duration(seconds: 25),
          const Duration(seconds: 15),
        ]);
        expect(player.position, const Duration(seconds: 25));
        final pipButton = find.byKey(
          const ValueKey<String>('camera_pip_button'),
        );
        if (pipButton.evaluate().isNotEmpty) {
          await tester.tap(pipButton, warnIfMissed: false);
          await tester.pump();
        }
        expect(h.calls.where((c) => c.method == 'enterPiP'), isEmpty);

        backGate.complete();
        await tester.pump();
        await tester.pump();
        expect(player.position, const Duration(seconds: 15));
        await tester.tap(pipButton);
        await tester.pump();
        final enter = h.calls.singleWhere((c) => c.method == 'enterPiP');
        expect((enter.arguments as Map)['positionMs'], 15000);
      },
    );

    testWidgets(
      'a rejected inline seek fails the recording without an unhandled error',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = h.hlsFactory.created.single;
        final pipButton = find.byKey(
          const ValueKey<String>('camera_pip_button'),
        );
        expect(pipButton, findsOneWidget);

        final seekGate = player.seekGate = Completer<void>();
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_forward_10_button')),
        );
        await tester.pump();
        expect(pipButton, findsNothing);

        seekGate.completeError(StateError('seek rejected'));
        await tester.pump();
        await tester.pump();

        expect(tester.takeException(), isNull);
        expect(find.text('Could not play this recording.'), findsOneWidget);
        expect(player.position, const Duration(seconds: 15));
        expect(player.isPlaying, isFalse);

        player
          ..currentPosition = player.totalDuration
          ..playing = false;
        player.onStateChanged?.call();
        await tester.pump();
        await tester.pump();
        expect(h.playbackRequests, 1);
        expect(h.hlsFactory.created, [same(player)]);
      },
    );

    testWidgets(
      'a queued inline seek never runs after the seek before it fails the recording',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.android,
        );
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = h.hlsFactory.created.single;
        expect(player.isPlaying, isTrue);

        final forwardGate = player.seekGate = Completer<void>();
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_forward_10_button')),
        );
        await tester.pump();
        player.seekGate = null;
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_back_10_button')),
        );
        await tester.pump();

        forwardGate.completeError(StateError('seek rejected'));
        await tester.pump();
        await tester.pump();
        await tester.pump();

        expect(tester.takeException(), isNull);
        expect(player.seekRequests, [const Duration(seconds: 25)]);
        expect(find.text('Could not play this recording.'), findsOneWidget);
        expect(player.isPlaying, isFalse);
        expect(h.hlsFactory.created, [same(player)]);
      },
    );

    testWidgets(
      'a queued inline seek never runs against a player whose ticket expired during the seek before it',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.android,
        );
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = h.hlsFactory.created.single;

        final forwardGate = player.seekGate = Completer<void>();
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_forward_10_button')),
        );
        await tester.pump();
        player.seekGate = null;
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_back_10_button')),
        );
        await tester.pump();

        final renewalGate = h.playbackGate = Completer<void>();
        player.ticketExpired = true;
        player.onStateChanged!();
        await tester.pump();
        expect(h.playbackRequests, 2);
        forwardGate.complete();
        await tester.pump();
        await tester.pump();
        expect(player.seekRequests, [const Duration(seconds: 25)]);

        h.playbackGate = null;
        renewalGate.complete();
        await tester.pump();
        await tester.pump();
        expect(player.seekRequests, [const Duration(seconds: 25)]);
        expect(
          h.playbackBodies.last['from_us'],
          (h.playbackBodies.first['from_us']! as int) +
              const Duration(seconds: 15).inMicroseconds,
        );
      },
    );

    testWidgets(
      'an unresolved seek on a retired player does not block seeking or iOS PiP on its replacement',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final first = h.hlsFactory.created.single;

        first.seekGate = Completer<void>();
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_forward_10_button')),
        );
        await tester.pump();
        first.ticketExpired = true;
        first.onStateChanged!();
        await tester.pump();
        await tester.pump();
        await tester.pump();
        expect(h.playbackRequests, 2);
        final replacement = h.hlsFactory.created.last;
        expect(replacement, isNot(same(first)));
        expect(replacement.isInitialized, isTrue);

        final seeksBefore = replacement.seeks.length;
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_forward_10_button')),
        );
        await tester.pump();
        await tester.pump();
        expect(replacement.seeks, hasLength(seeksBefore + 1));

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        final enter = h.calls.singleWhere((c) => c.method == 'enterPiP');
        expect(
          (enter.arguments as Map)['playlistUrl'],
          replacement.uri.toString(),
        );
      },
    );

    testWidgets(
      'iOS PiP entry waits for an in-flight ticket renewal and opens on the renewed playlist',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = h.hlsFactory.created.single;

        final renewalGate = h.playbackGate = Completer<void>();
        player.ticketExpired = true;
        player.onStateChanged!();
        await tester.pump();
        expect(h.playbackRequests, 2);

        final pipButton = find.byKey(
          const ValueKey<String>('camera_pip_button'),
        );
        if (pipButton.evaluate().isNotEmpty) {
          await tester.tap(pipButton, warnIfMissed: false);
          await tester.pump();
        }
        expect(h.calls.where((c) => c.method == 'enterPiP'), isEmpty);

        h.playbackGate = null;
        renewalGate.complete();
        await tester.pump();
        await tester.pump();
        final replacement = h.hlsFactory.created.last;
        expect(replacement, isNot(same(player)));

        await tester.tap(pipButton);
        await tester.pump();
        final enter = h.calls.singleWhere((c) => c.method == 'enterPiP');
        expect(
          (enter.arguments as Map)['playlistUrl'],
          replacement.uri.toString(),
        );
      },
    );

    testWidgets(
      'a queued inline seek that dequeues while the app is backgrounded is applied when the app returns',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.android,
        );
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = h.hlsFactory.created.single;
        expect(player.position, const Duration(seconds: 15));

        final forwardGate = player.seekGate = Completer<void>();
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_forward_10_button')),
        );
        await tester.pump();
        player.seekGate = null;
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_back_10_button')),
        );
        await tester.pump();

        _dispatchBackgroundLifecycle(tester);
        await tester.pump();
        forwardGate.complete();
        await tester.pump();
        await tester.pump();
        expect(player.seekRequests, [const Duration(seconds: 25)]);

        _dispatchForegroundLifecycle(tester);
        await tester.pump();
        await tester.pump();
        expect(player.seekRequests, [
          const Duration(seconds: 25),
          const Duration(seconds: 15),
        ]);
        expect(player.position, const Duration(seconds: 15));
        expect(h.hlsFactory.created, [same(player)]);
      },
    );

    testWidgets(
      'previous and next taps with no playable blocks keep an active iOS PiP session bound to the playing recording',
      (tester) async {
        final clipStart = _fixedNow.subtract(const Duration(minutes: 10));
        final hit = CameraSemanticSearchHit(
          cameraSourceId: _camId,
          cameraDisplayName: 'North gate',
          visualFrameId: 'frame-synthetic-hit',
          clipStartUs: clipStart.microsecondsSinceEpoch,
          clipEndUs: clipStart
              .add(const Duration(seconds: 6))
              .microsecondsSinceEpoch,
          bestTimelineTsUs: clipStart
              .add(const Duration(seconds: 1))
              .microsecondsSinceEpoch,
          score: 0.9,
          objectClass: 'person',
          bbox: const CameraBbox(x1: 0.1, y1: 0.2, x2: 0.4, y2: 0.8),
        );
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
          initialSearchHit: hit,
          emptyTimeline: true,
        );
        final player = h.hlsFactory.created.single;
        expect(player.isPlaying, isTrue);

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        expect(player.isPlaying, isFalse);

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_prev_block_button')),
        );
        await tester.pump();
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_next_block_button')),
        );
        await tester.pump();
        expect(h.playbackRequests, 1);

        await h.emitNativeEvent(tester, {
          'event': 'restored',
          'inPipWindow': false,
          'positionMs': 4000,
          'isPlaying': true,
          'playIntent': true,
        });
        await tester.pump();
        await tester.pump();
        expect(player.seeks.last, const Duration(seconds: 4));
        expect(player.isPlaying, isTrue);
        expect(h.hlsFactory.created, [same(player)]);
      },
    );

    testWidgets(
      'overlapping inline seeks that complete out of order land on the last requested position',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = h.hlsFactory.created.single;
        expect(player.position, const Duration(seconds: 15));

        final forwardGate = player.seekGate = Completer<void>();
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_forward_10_button')),
        );
        await tester.pump();
        final backGate = player.seekGate = Completer<void>();
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_back_10_button')),
        );
        await tester.pump();

        backGate.complete();
        await tester.pump();
        await tester.pump();
        forwardGate.complete();
        await tester.pump();
        await tester.pump();

        expect(player.position, const Duration(seconds: 15));
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        final enter = h.calls.singleWhere((c) => c.method == 'enterPiP');
        expect((enter.arguments as Map)['positionMs'], 15000);
      },
    );

    testWidgets(
      'inline transport is ignored while an expired ticket is being renewed',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.android,
        );
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = h.hlsFactory.created.single;
        expect(player.isPlaying, isTrue);

        final renewalGate = h.playbackGate = Completer<void>();
        player.ticketExpired = true;
        player.onStateChanged!();
        await tester.pump();
        expect(h.playbackRequests, 2);

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_forward_10_button')),
          warnIfMissed: false,
        );
        await tester.pump();
        expect(player.seekRequests, isEmpty);

        h.playbackGate = null;
        renewalGate.complete();
        await tester.pump();
        await tester.pump();

        expect(
          h.playbackBodies.last['from_us'],
          (h.playbackBodies.first['from_us']! as int) +
              const Duration(seconds: 15).inMicroseconds,
        );
        final replacement = h.hlsFactory.created.last;
        expect(replacement, isNot(same(player)));
      },
    );

    testWidgets(
      'a next window that loads while a seek back is outstanding does not replace the sought window',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.android,
        );
        final hlsFactory = h.hlsFactory;
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = hlsFactory.created.single;

        final playbackGate = h.playbackGate = Completer<void>();
        player
          ..totalDuration = const Duration(minutes: 10)
          ..currentPosition = const Duration(minutes: 10)
          ..playing = false;
        player.onStateChanged!();
        await tester.pump();
        expect(h.playbackRequests, 2);

        final seekGate = player.seekGate = Completer<void>();
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_back_10_button')),
        );
        await tester.pump();
        h.playbackGate = null;
        playbackGate.complete();
        await tester.pump();
        await tester.pump();
        expect(hlsFactory.created, hasLength(1));
        expect(player.disposed, isFalse);

        seekGate.complete();
        await tester.pump();
        await tester.pump();
        expect(hlsFactory.created, hasLength(1));
        expect(player.disposed, isFalse);
        expect(player.position, const Duration(minutes: 9, seconds: 50));
      },
    );

    testWidgets(
      'restoring iOS PiP while the renewed native item is still loading keeps playing per the native play intent',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.iOS,
        );
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        _dispatchBackgroundLifecycle(tester);
        await tester.pump();

        await h.emitNativeEvent(tester, {
          'event': 'failed',
          'inPipWindow': false,
          'positionMs': 30000,
          'authError': true,
        });
        await tester.pump();
        await tester.pump();
        expect(h.playbackRequests, 2);
        expect(h.nativePlaylistUrl, contains('synthetic-ticket-2'));

        await h.emitNativeEvent(tester, {
          'event': 'restored',
          'inPipWindow': false,
          'positionMs': 30000,
          'isPlaying': false,
          'playIntent': true,
        });
        _dispatchForegroundLifecycle(tester);
        await tester.pump();
        await tester.pump();

        final replacement = h.hlsFactory.created.last;
        expect(replacement.uri.path, contains('synthetic-ticket-2'));
        expect(replacement.seeks, [const Duration(seconds: 30)]);
        expect(replacement.isPlaying, isTrue);
      },
    );

    testWidgets(
      'an inline pause survives a ticket renewal triggered by a later seek',
      (tester) async {
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.android,
        );
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = h.hlsFactory.created.single;
        expect(player.isPlaying, isTrue);

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_play_pause_button')),
        );
        await tester.pump();
        expect(player.isPlaying, isFalse);

        player.seekExpiresTicket = true;
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_forward_10_button')),
        );
        await tester.pump();
        await tester.pump();
        await tester.pump();

        expect(h.playbackRequests, 2);
        final replacement = h.hlsFactory.created.last;
        expect(replacement, isNot(same(player)));
        expect(replacement.isInitialized, isTrue);
        expect(replacement.isPlaying, isFalse);
        expect(replacement.playCount, 0);
        expect(
          h.playbackBodies.last['from_us'],
          (h.playbackBodies.first['from_us']! as int) +
              const Duration(seconds: 25).inMicroseconds,
        );
      },
    );

    testWidgets(
      'Android live auto-entry is disarmed while App Lock covers a restored camera and re-armed after unlock',
      (tester) async {
        final appLock = AppLockController(
          authProvider: const _FakeDeviceAuth(),
          initialTimeoutSeconds: 0,
        );
        final h = await _RecordingHarness.mount(
          tester,
          platform: TargetPlatform.android,
          isAppLocked: () => appLock.isLocked,
          waitUntilUnlocked: appLock.waitUntilUnlocked,
        );
        final peer = h.peerFactory.created.single;
        peer.onConnectionState?.call('connected');
        peer.onFirstFrame?.call();
        await tester.pump();
        Object? autoEnter() =>
            (h.calls.lastWhere((c) => c.method == 'updatePiPState').arguments
                as Map)['autoEnterAllowed'];
        expect(autoEnter(), isTrue);

        await h.emitNativeEvent(tester, {
          'event': 'active',
          'inPipWindow': true,
        });
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        await tester.pump();

        // Restoring locks the app; pressing Home now must not shrink the
        // lock screen into PiP.
        appLock.lock();
        await h.emitNativeEvent(tester, {'event': 'restored'});
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
        expect(peer.disposed, isFalse);
        expect(autoEnter(), isFalse);

        expect(await appLock.unlock(), isTrue);
        await tester.pump();
        expect(autoEnter(), isTrue);
      },
    );

    testWidgets(
      'a dropped WebRTC connection exits PiP before unreachable viewer and relay close requests finish',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        var relayOpenCount = 0;
        final peerFactory = _PipFakePeerFactory();
        final hlsFactory = _PipFakeHlsFactory();
        final calls = <MethodCall>[];

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              const MethodChannel(MethodChannelCameraPipBridge.channelName),
              (call) async {
                calls.add(call);
                if (call.method == 'isSupported') return true;
                if (call.method == 'enterPiP') return true;
                return null;
              },
            );
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(
                const MethodChannel(MethodChannelCameraPipBridge.channelName),
                null,
              );
        });

        final viewerCloseGate = Completer<void>();
        final viewerCloseRequests = <MobileHttpRequest>[];
        final relayCloseRequests = <MobileHttpRequest>[];
        final httpClient = _FakeHttpClient((req) {
          final path = req.uri.path;
          if (path ==
                  '/api/camera-relay-sessions/$_relayId/webrtc/session/$_viewerId' &&
              req.method == 'DELETE') {
            viewerCloseRequests.add(req);
            return viewerCloseGate.future.then((_) => _json(200, {'ok': true}));
          }
          if (path == '/api/camera-relay-sessions/$_relayId/close' &&
              req.method == 'POST') {
            relayCloseRequests.add(req);
            return _json(200, {
              'data': {
                'id': _relayId,
                'camera_source_id': _camId,
                'status': 'closed',
                'playback_state': 'closed',
              },
            });
          }
          if (path == '/api/cameras/$_camId/snapshot' ||
              path.startsWith('/api/cameras/$_camId/timeline/thumbnails/')) {
            return _png(_fixedNow);
          }
          if (path == '/api/camera-relay-sessions' && req.method == 'POST') {
            relayOpenCount++;
            return _json(200, {
              'data': {
                'id': _relayId,
                'camera_source_id': _camId,
                'status': relayOpenCount == 1 ? 'active' : 'closed',
                'playback_state': relayOpenCount == 1 ? 'ready' : 'closed',
                'webrtc_enabled': relayOpenCount == 1,
                'ice_servers': [],
              },
            });
          }
          if (path == '/api/camera-relay-sessions/$_relayId/webrtc/session' &&
              req.method == 'POST') {
            return _json(200, {
              'data': {
                'relay_session_id': _relayId,
                'viewer_session_id': _viewerId,
                'offer_sdp': 'v=0\r\ns=synthetic-offer\r\n',
                'ice_servers': [],
                'remote_ice_candidates': [],
                'ice_gathering_state': 'complete',
              },
            });
          }
          if (path.endsWith('/answer')) {
            return _json(200, {
              'data': {
                'relay_session_id': _relayId,
                'viewer_session_id': _viewerId,
                'remote_ice_candidates': [],
                'ice_gathering_state': 'complete',
              },
            });
          }
          if (path == '/api/cameras/$_camId/timeline') {
            return _json(200, {
              'data': {
                'camera_source_id': _camId,
                'from_us': _fixedNow
                    .subtract(const Duration(hours: 2))
                    .microsecondsSinceEpoch,
                'to_us': _fixedNow.microsecondsSinceEpoch,
                'blocks': [],
                'gaps': [],
                'buckets': [],
              },
            });
          }
          return _json(200, {'ok': true});
        });

        final api = CameraApi(
          api: ServiceRadarApi(httpClient: httpClient, now: () => _fixedNow),
          httpClient: httpClient,
          baseUri: _baseUri,
          auth: _FakeAuth(),
          now: () => _fixedNow,
        );
        final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
        addTearDown(queue.dispose);
        final pipController = CameraPipController();
        addTearDown(pipController.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildShiftTheme(Brightness.light, TargetPlatform.iOS),
            home: CameraDetailScreen(
              camera: _makeCamera(),
              api: api,
              snapshotQueue: queue,
              baseUri: _baseUri,
              bootstrap: _makeBootstrap(),
              liveRegistry: CameraLiveSessionRegistry(),
              peerFactory: peerFactory,
              hlsPlayerFactory: hlsFactory,
              pipController: pipController,
              isMeteredNetwork: () => false,
              now: _fixedNow,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        peerFactory.created.first.onConnectionState?.call('connected');
        peerFactory.created.first.onFirstFrame?.call();
        await tester.pump();

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await _emitNativePipEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        expect(pipController.isPipActive, isTrue);

        expect(find.text('Live'), findsWidgets);

        peerFactory.created.first.onConnectionState?.call('closed');
        await tester.pump();

        // The viewer DELETE is still unanswered, yet the local peer is
        // released and PiP has exited; the relay close waits behind it.
        expect(viewerCloseRequests, hasLength(1));
        expect(relayCloseRequests, isEmpty);
        expect(peerFactory.created.first.disposed, isTrue);
        expect(pipController.isPipActiveOrEntering, isFalse);
        expect(calls.where((c) => c.method == 'exitPiP'), hasLength(1));
        expect(find.text('Live'), findsNothing);

        // Once the delayed viewer response arrives, the relay is closed too.
        viewerCloseGate.complete();
        await tester.pump();
        await tester.pump();
        expect(relayCloseRequests, isNotEmpty);
        expect(viewerCloseRequests.first.method, 'DELETE');
      },
    );

    testWidgets(
      'PiP entry that fails after the app backgrounds stops live WebRTC like a background pause',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        var closeRelayCalls = 0;
        final peerFactory = _PipFakePeerFactory();
        final enterResult = Completer<bool>();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              const MethodChannel(MethodChannelCameraPipBridge.channelName),
              (call) async {
                if (call.method == 'isSupported') return true;
                if (call.method == 'enterPiP') return enterResult.future;
                return null;
              },
            );
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(
                const MethodChannel(MethodChannelCameraPipBridge.channelName),
                null,
              );
        });

        final httpClient = _FakeHttpClient((req) {
          final path = req.uri.path;
          if (path == '/api/cameras/$_camId/snapshot' ||
              path.startsWith('/api/cameras/$_camId/timeline/thumbnails/')) {
            return _png(_fixedNow);
          }
          if (path == '/api/camera-relay-sessions' && req.method == 'POST') {
            return _json(200, {
              'data': {
                'id': _relayId,
                'camera_source_id': _camId,
                'status': 'active',
                'playback_state': 'ready',
                'webrtc_enabled': true,
                'ice_servers': [],
              },
            });
          }
          if (path == '/api/camera-relay-sessions/$_relayId/webrtc/session' &&
              req.method == 'POST') {
            return _json(200, {
              'data': {
                'relay_session_id': _relayId,
                'viewer_session_id': _viewerId,
                'offer_sdp': 'v=0\r\ns=synthetic-offer\r\n',
                'ice_servers': [],
                'remote_ice_candidates': [],
                'ice_gathering_state': 'complete',
              },
            });
          }
          if (path.endsWith('/answer')) {
            return _json(200, {
              'data': {
                'relay_session_id': _relayId,
                'viewer_session_id': _viewerId,
                'remote_ice_candidates': [],
                'ice_gathering_state': 'complete',
              },
            });
          }
          if (path == '/api/camera-relay-sessions/$_relayId/close') {
            closeRelayCalls++;
            return _json(200, {
              'data': {
                'id': _relayId,
                'camera_source_id': _camId,
                'status': 'closed',
                'playback_state': 'closed',
                'webrtc_enabled': true,
              },
            });
          }
          if (path == '/api/cameras/$_camId/timeline') {
            return _json(200, {
              'data': {
                'camera_source_id': _camId,
                'from_us': _fixedNow
                    .subtract(const Duration(hours: 2))
                    .microsecondsSinceEpoch,
                'to_us': _fixedNow.microsecondsSinceEpoch,
                'blocks': [],
                'gaps': [],
                'buckets': [],
              },
            });
          }
          return _json(200, {'ok': true});
        });

        final api = CameraApi(
          api: ServiceRadarApi(httpClient: httpClient, now: () => _fixedNow),
          httpClient: httpClient,
          baseUri: _baseUri,
          auth: _FakeAuth(),
          now: () => _fixedNow,
        );
        final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
        addTearDown(queue.dispose);
        final pipController = CameraPipController();
        addTearDown(pipController.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildShiftTheme(Brightness.light, TargetPlatform.iOS),
            home: CameraDetailScreen(
              camera: _makeCamera(),
              api: api,
              snapshotQueue: queue,
              baseUri: _baseUri,
              bootstrap: _makeBootstrap(),
              liveRegistry: CameraLiveSessionRegistry(),
              peerFactory: peerFactory,
              hlsPlayerFactory: _PipFakeHlsFactory(),
              pipController: pipController,
              isMeteredNetwork: () => false,
              now: _fixedNow,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        peerFactory.created.first.onConnectionState?.call('connected');
        peerFactory.created.first.onFirstFrame?.call();
        await tester.pump();

        // iOS waits for PiP to become possible while the app backgrounds.
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        expect(pipController.isPipActiveOrEntering, isTrue);
        _dispatchBackgroundLifecycle(tester);
        await tester.pump();
        expect(peerFactory.created.first.disposed, isFalse);

        // Native entry times out without ever emitting a stopped event.
        enterResult.complete(false);
        await tester.pump();
        await tester.pump();

        expect(pipController.isPipActiveOrEntering, isFalse);
        expect(peerFactory.created.first.disposed, isTrue);
        expect(closeRelayCalls, 1);
      },
    );

    testWidgets(
      'failed second enterPiP after a prior restore clears stale restore state so background AppLock still fires',
      (tester) async {
        var allowEnter = true;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              const MethodChannel(MethodChannelCameraPipBridge.channelName),
              (call) async {
                if (call.method == 'isSupported') return true;
                if (call.method == 'enterPiP') return allowEnter;
                return null;
              },
            );
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(
                const MethodChannel(MethodChannelCameraPipBridge.channelName),
                null,
              );
        });

        final store = await _seededStore(lockTimeoutSeconds: 0);
        final clock = FakeClock(_fixedNow);
        final httpClient = _FakeHttpClient((req) {
          if (req.uri.path == '/api/mobile/v1/bootstrap') {
            return _json(200, {
              'api_level': 1,
              'user': {
                'id': 'user-synthetic-1',
                'display_name': 'Example Operator',
                'email': 'operator@example.com',
                'role': 'admin',
              },
              'permissions': ['cameras.view'],
              'features': [
                {'id': 'cameras', 'available': true},
                {'id': 'camera_live_view', 'available': true},
              ],
            });
          }
          if (req.uri.path == '/api/query') {
            return _json(200, {'results': [], 'pagination': {}});
          }
          return _json(404, {'error': 'not_found'});
        });
        final container = ProviderContainer(
          overrides: [
            secureKeyValueStoreProvider.overrideWithValue(store),
            mobileHttpClientProvider.overrideWithValue(httpClient),
            deviceAuthProvider.overrideWithValue(const _FakeDeviceAuth()),
            clockProvider.overrideWithValue(clock),
          ],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: const ServiceRadarRouterView(),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(
          find.byKey(const ValueKey<String>('app_lock_unlock_button')),
        );
        await tester.pumpAndSettle();

        final pip = container.read(cameraPipControllerProvider);
        const ctx = CameraPipPlaybackContext(
          mode: CameraPipMode.webrtc,
          textureId: 99,
        );

        // First PiP cycle succeeds and restores cleanly.
        expect(await pip.enterPiP(ctx), isTrue);
        await _emitNativePipEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        await _emitNativePipEvent(tester, {'event': 'restored'});
        expect(container.read(appLockControllerProvider).isPipActive, isFalse);

        // App backgrounds right as a second enterPiP attempt fails synchronously.
        allowEnter = false;
        final enterFuture = pip.enterPiP(ctx);
        for (final state in const [
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.paused,
        ]) {
          tester.binding.handleAppLifecycleStateChanged(state);
        }
        expect(await enterFuture, isFalse);
        await tester.pump();

        expect(container.read(appLockControllerProvider).isPipActive, isFalse);
        expect(container.read(appLockControllerProvider).isLocked, isTrue);

        for (final state in const [
          AppLifecycleState.hidden,
          AppLifecycleState.inactive,
          AppLifecycleState.resumed,
        ]) {
          tester.binding.handleAppLifecycleStateChanged(state);
        }
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey<String>('app_lock_screen')),
          findsOneWidget,
        );
      },
    );
  });
}
