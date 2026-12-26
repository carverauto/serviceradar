import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/app/router.dart';
import 'package:serviceradar_mobile/core/core.dart';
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
  void Function(String)? onConnectionState;
  void Function()? onFirstFrame;

  @override
  int? get videoTextureId => disposed ? null : _textureId;

  @override
  Future<String> acceptOfferAndCreateAnswer({
    required String offerSdp,
    required List<CameraIceServer> iceServers,
    required void Function(CameraIceCandidate) onLocalCandidate,
    required void Function(String connectionState) onConnectionState,
    required void Function() onFirstFrame,
  }) async {
    this.onConnectionState = onConnectionState;
    this.onFirstFrame = onFirstFrame;
    return 'v=0\r\ns=synthetic-answer\r\n';
  }

  @override
  Future<void> addRemoteCandidate(CameraIceCandidate candidate) async {}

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
  int pauseCount = 0;
  int playCount = 0;
  Completer<void>? initGate;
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
    if (seekExpiresTicket) {
      ticketExpired = true;
      onStateChanged?.call();
      return;
    }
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

    test('AppLockController defers background lock while PiP is active', () {
      final clock = FakeClock(DateTime.utc(2026, 6, 15, 12, 0));
      final lock = AppLockController(
        authProvider: const _FakeDeviceAuth(),
        clock: clock,
        initialTimeoutSeconds: 0,
      );

      // Entering PiP suppresses background lock even with immediate timeout (0s).
      lock.setPipActive(true);
      lock.onBackground();
      clock.advance(const Duration(minutes: 10));
      expect(lock.isLocked, isFalse);
      expect(lock.onForeground(), isFalse);

      // Restoring PiP directly to foreground stays unlocked.
      lock.setPipActive(false, isAppInBackground: false);
      expect(lock.isLocked, isFalse);

      // Closing PiP in background with timeout == 0 locks immediately.
      lock.setPipActive(true);
      lock.onBackground();
      lock.setPipActive(false, isAppInBackground: true);
      expect(lock.isLocked, isTrue);

      // With timeout > 0, closing PiP in background starts timer from PiP stop.
      final timedLock = AppLockController(
        authProvider: const _FakeDeviceAuth(),
        clock: clock,
        initialTimeoutSeconds: 60,
      );
      timedLock.setPipActive(true);
      timedLock.onBackground();
      clock.advance(const Duration(minutes: 5));
      timedLock.setPipActive(false, isAppInBackground: true);
      expect(timedLock.isLocked, isFalse);
      clock.advance(const Duration(seconds: 30));
      expect(timedLock.onForeground(), isFalse);

      timedLock.setPipActive(true);
      timedLock.onBackground();
      timedLock.setPipActive(false, isAppInBackground: true);
      clock.advance(const Duration(seconds: 61));
      expect(timedLock.onForeground(), isTrue);
    });
  });

  group('CameraDetailScreen + AppLockGate PiP integration', () {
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

        // Android transitions Activity to paused while shrunk in PiP window.
        for (final state in const [
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.paused,
        ]) {
          tester.binding.handleAppLifecycleStateChanged(state);
        }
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

        // Restoring PiP to foreground keeps the existing peer and stays unlocked.
        await _emitNativePipEvent(tester, {'event': 'restored'});
        for (final state in const [
          AppLifecycleState.hidden,
          AppLifecycleState.inactive,
          AppLifecycleState.resumed,
        ]) {
          tester.binding.handleAppLifecycleStateChanged(state);
        }
        await tester.pump();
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
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final peerFactory = _PipFakePeerFactory();
        final hlsFactory = _PipFakeHlsFactory();
        final calls = <MethodCall>[];
        var playbackRequests = 0;
        final playbackBodies = <Map<String, Object?>>[];
        var rejectPlayback = false;
        Completer<void>? playbackGate;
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

        final blockStart = _fixedNow.subtract(const Duration(minutes: 15));
        final blockEnd = _fixedNow.subtract(const Duration(minutes: 5));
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
          if (path == '/api/mobile/v1/cameras/$_camId/playback') {
            playbackRequests++;
            final body =
                jsonDecode(utf8.decode(req.body!)) as Map<String, Object?>;
            playbackBodies.add(body);
            if (rejectPlayback) {
              return _json(403, {'error': 'forbidden'});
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
            final gate = playbackGate;
            return gate == null ? response : gate.future.then((_) => response);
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
                peerFactory: peerFactory,
                hlsPlayerFactory: hlsFactory,
                pipController: pipController,
                isMeteredNetwork: () => false,
                now: _fixedNow,
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));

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
        await _emitNativePipEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        // Dart video_player pauses while native AVPlayer drives iOS PiP.
        expect(player.isPlaying, isFalse);

        // Background lifecycle during PiP does not exit recording mode.
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        expect(find.text('Back to live'), findsOneWidget);
        expect(playbackRequests, 1);

        // Native AVPlayer reports progress within 60s of the 10-minute
        // window end, so the next window is prefetched without Dart playback.
        await _emitNativePipEvent(tester, {
          'event': 'progress',
          'inPipWindow': false,
          'positionMs': const Duration(minutes: 9, seconds: 30).inMilliseconds,
          'isPlaying': true,
        });
        await tester.pump();
        expect(playbackRequests, 2);

        // The native item ends: the prefetched window becomes active and
        // the native PiP player is pointed at it while PiP stays open. No
        // inline player is built while the app is in the background; the
        // replacement is created on restore and is still initializing,
        // although its video controller already reports initialized.
        hlsFactory
          ..holdInitialization = true
          ..reportInitializedBeforeReady = true;
        await _emitNativePipEvent(tester, {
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
        await _emitNativePipEvent(tester, {
          'event': 'restored',
          'inPipWindow': false,
          'positionMs': 95000,
          'isPlaying': true,
        });
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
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
        await _emitNativePipEvent(tester, {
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

        await _emitNativePipEvent(tester, {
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
        await _emitNativePipEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        final requestsBeforeFailure = playbackRequests;
        await _emitNativePipEvent(tester, {
          'event': 'failed',
          'inPipWindow': false,
          'positionMs': 30000,
          'authError': true,
        });
        await tester.pump();
        expect(playbackRequests, requestsBeforeFailure + 1);
        expect(
          playbackBodies.last['from_us'],
          (playbackBodies[1]['from_us']! as int) +
              const Duration(seconds: 30).inMicroseconds,
        );
        expect(calls.where((c) => c.method == 'exitPiP'), isEmpty);

        await _emitNativePipEvent(tester, {
          'event': 'failed',
          'inPipWindow': false,
          'positionMs': 0,
          'authError': false,
        });
        await tester.pump();
        expect(playbackRequests, requestsBeforeFailure + 1);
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
        await _emitNativePipEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        rejectPlayback = true;
        final requestsBeforeRefusal = playbackRequests;
        await _emitNativePipEvent(tester, {
          'event': 'failed',
          'inPipWindow': false,
          'positionMs': 5000,
          'authError': true,
        });
        await tester.pump();
        await tester.pump();
        expect(playbackRequests, requestsBeforeRefusal + 1);
        expect(calls.where((c) => c.method == 'exitPiP'), hasLength(2));
        expect(pipController.isPipActiveOrEntering, isFalse);
        expect(
          find.byKey(const ValueKey<String>('camera_pip_button')),
          findsNothing,
        );

        // A ticket renewal still in flight when PiP is dismissed in the
        // foreground does not restart the inline player once it resolves.
        rejectPlayback = false;
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_pip_button')),
        );
        await tester.pump();
        await _emitNativePipEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        for (final positionMs in [20000, 21000]) {
          await _emitNativePipEvent(tester, {
            'event': 'progress',
            'inPipWindow': false,
            'positionMs': positionMs,
            'isPlaying': true,
          });
        }
        final gate = Completer<void>();
        playbackGate = gate;
        final playersBeforeRenewal = hlsFactory.created.length;
        await _emitNativePipEvent(tester, {
          'event': 'failed',
          'inPipWindow': false,
          'positionMs': 20000,
          'authError': true,
        });
        await tester.pump();
        await _emitNativePipEvent(tester, {
          'event': 'stopped',
          'inPipWindow': false,
          'positionMs': 20000,
          'isPlaying': true,
        });
        playbackGate = null;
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
        await _emitNativePipEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        for (final positionMs in [1000, 2000]) {
          await _emitNativePipEvent(tester, {
            'event': 'progress',
            'inPipWindow': false,
            'positionMs': positionMs,
            'isPlaying': true,
          });
        }
        final requestsBeforeRefusals = playbackRequests;
        final exitsBeforeRefusals = calls
            .where((c) => c.method == 'exitPiP')
            .length;
        for (var attempt = 0; attempt < 3; attempt++) {
          await _emitNativePipEvent(tester, {
            'event': 'progress',
            'inPipWindow': false,
            'positionMs': 0,
            'isPlaying': true,
          });
          await _emitNativePipEvent(tester, {
            'event': 'failed',
            'inPipWindow': false,
            'positionMs': 1000,
            'authError': true,
          });
          await tester.pump();
          await tester.pump();
        }
        expect(playbackRequests, requestsBeforeRefusals + 2);
        expect(
          calls.where((c) => c.method == 'exitPiP'),
          hasLength(exitsBeforeRefusals + 1),
        );
      },
    );

    testWidgets(
      'restoring iOS PiP renews an inline player that expired at the native playback position',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final peerFactory = _PipFakePeerFactory();
        final hlsFactory = _PipFakeHlsFactory();
        final calls = <MethodCall>[];
        var playbackRequests = 0;
        final playbackBodies = <Map<String, Object?>>[];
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

        final blockStart = _fixedNow.subtract(const Duration(minutes: 15));
        final blockEnd = _fixedNow.subtract(const Duration(minutes: 5));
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
          if (path == '/api/mobile/v1/cameras/$_camId/playback') {
            playbackRequests++;
            final body =
                jsonDecode(utf8.decode(req.body!)) as Map<String, Object?>;
            playbackBodies.add(body);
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
            return response;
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
                peerFactory: peerFactory,
                hlsPlayerFactory: hlsFactory,
                pipController: pipController,
                isMeteredNetwork: () => false,
                now: _fixedNow,
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));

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
        await _emitNativePipEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        // Dart video_player pauses while native AVPlayer drives iOS PiP.
        expect(player.isPlaying, isFalse);

        player.ticketExpired = true;
        player.onStateChanged!();
        await tester.pump();
        expect(playbackRequests, 1);

        await _emitNativePipEvent(tester, {
          'event': 'progress',
          'inPipWindow': false,
          'positionMs': 95000,
          'isPlaying': true,
        });
        await _emitNativePipEvent(tester, {
          'event': 'restored',
          'inPipWindow': false,
          'positionMs': 95000,
          'isPlaying': true,
        });
        await tester.pump();
        await tester.pump();

        expect(playbackRequests, 2);
        expect(
          playbackBodies.last['from_us'],
          (playbackBodies.first['from_us']! as int) +
              const Duration(seconds: 95).inMicroseconds,
        );
      },
    );

    testWidgets(
      'a replacement inline player that fails initialization after restore renews at the restored position',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final peerFactory = _PipFakePeerFactory();
        final hlsFactory = _PipFakeHlsFactory();
        final calls = <MethodCall>[];
        var playbackRequests = 0;
        final playbackBodies = <Map<String, Object?>>[];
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

        final blockStart = _fixedNow.subtract(const Duration(minutes: 15));
        final blockEnd = _fixedNow.subtract(const Duration(minutes: 5));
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
          if (path == '/api/mobile/v1/cameras/$_camId/playback') {
            playbackRequests++;
            final body =
                jsonDecode(utf8.decode(req.body!)) as Map<String, Object?>;
            playbackBodies.add(body);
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
            return response;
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
                peerFactory: peerFactory,
                hlsPlayerFactory: hlsFactory,
                pipController: pipController,
                isMeteredNetwork: () => false,
                now: _fixedNow,
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));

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
        await _emitNativePipEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        // Dart video_player pauses while native AVPlayer drives iOS PiP.
        expect(player.isPlaying, isFalse);

        hlsFactory.holdInitialization = true;
        await _emitNativePipEvent(tester, {
          'event': 'failed',
          'inPipWindow': false,
          'positionMs': 30000,
          'authError': true,
        });
        await tester.pump();
        await tester.pump();
        expect(playbackRequests, 2);
        final replacement = hlsFactory.created.last;
        expect(replacement.isInitialized, isFalse);

        await _emitNativePipEvent(tester, {
          'event': 'restored',
          'inPipWindow': false,
          'positionMs': 95000,
          'isPlaying': true,
        });
        replacement.ticketExpired = true;
        replacement.initGate!.complete();
        await tester.pump();
        await tester.pump();

        expect(playbackRequests, 3);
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
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final peerFactory = _PipFakePeerFactory();
        final hlsFactory = _PipFakeHlsFactory();
        final calls = <MethodCall>[];
        var playbackRequests = 0;
        Completer<void>? playbackGate;
        final playbackBodies = <Map<String, Object?>>[];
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

        final blockStart = _fixedNow.subtract(const Duration(minutes: 15));
        final blockEnd = _fixedNow.subtract(const Duration(minutes: 5));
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
          if (path == '/api/mobile/v1/cameras/$_camId/playback') {
            playbackRequests++;
            final body =
                jsonDecode(utf8.decode(req.body!)) as Map<String, Object?>;
            playbackBodies.add(body);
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
            final gate = playbackGate;
            return gate == null ? response : gate.future.then((_) => response);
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
                peerFactory: peerFactory,
                hlsPlayerFactory: hlsFactory,
                pipController: pipController,
                isMeteredNetwork: () => false,
                now: _fixedNow,
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));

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
        await _emitNativePipEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        // Dart video_player pauses while native AVPlayer drives iOS PiP.
        expect(player.isPlaying, isFalse);

        hlsFactory.holdInitialization = true;
        await _emitNativePipEvent(tester, {
          'event': 'failed',
          'inPipWindow': false,
          'positionMs': 30000,
          'authError': true,
        });
        await tester.pump();
        await tester.pump();
        expect(playbackRequests, 2);
        final replacement = hlsFactory.created.last;
        expect(replacement.isInitialized, isFalse);

        await _emitNativePipEvent(tester, {
          'event': 'restored',
          'inPipWindow': false,
          'positionMs': 95000,
          'isPlaying': true,
        });
        final renewalGate = playbackGate = Completer<void>();
        replacement.seekExpiresTicket = true;
        replacement.initGate!.complete();
        await tester.pump();
        await tester.pump();
        expect(replacement.playCount, 0);
        playbackGate = null;
        renewalGate.complete();
        await tester.pump();

        expect(playbackRequests, 3);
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
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final peerFactory = _PipFakePeerFactory();
        final hlsFactory = _PipFakeHlsFactory();
        final calls = <MethodCall>[];
        var playbackRequests = 0;
        final playbackBodies = <Map<String, Object?>>[];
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

        final blockStart = _fixedNow.subtract(const Duration(minutes: 15));
        final blockEnd = _fixedNow.subtract(const Duration(minutes: 5));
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
          if (path == '/api/mobile/v1/cameras/$_camId/playback') {
            playbackRequests++;
            final body =
                jsonDecode(utf8.decode(req.body!)) as Map<String, Object?>;
            playbackBodies.add(body);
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
            return response;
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
                peerFactory: peerFactory,
                hlsPlayerFactory: hlsFactory,
                pipController: pipController,
                isMeteredNetwork: () => false,
                now: _fixedNow,
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));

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
        await _emitNativePipEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        // Dart video_player pauses while native AVPlayer drives iOS PiP.
        expect(player.isPlaying, isFalse);

        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        await _emitNativePipEvent(tester, {
          'event': 'stopped',
          'inPipWindow': false,
          'positionMs': 95000,
          'isPlaying': false,
        });
        await tester.pump();
        expect(player.seeks, isEmpty);

        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
        expect(player.seeks, [const Duration(seconds: 95)]);
        expect(player.isPlaying, isFalse);
        expect(playbackRequests, 1);
      },
    );

    testWidgets(
      'a ticket renewal that completes after background PiP dismissal waits for the app to return before building a player',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final peerFactory = _PipFakePeerFactory();
        final hlsFactory = _PipFakeHlsFactory();
        final calls = <MethodCall>[];
        var playbackRequests = 0;
        Completer<void>? playbackGate;
        final playbackBodies = <Map<String, Object?>>[];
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

        final blockStart = _fixedNow.subtract(const Duration(minutes: 15));
        final blockEnd = _fixedNow.subtract(const Duration(minutes: 5));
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
          if (path == '/api/mobile/v1/cameras/$_camId/playback') {
            playbackRequests++;
            final body =
                jsonDecode(utf8.decode(req.body!)) as Map<String, Object?>;
            playbackBodies.add(body);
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
            final gate = playbackGate;
            return gate == null ? response : gate.future.then((_) => response);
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
                peerFactory: peerFactory,
                hlsPlayerFactory: hlsFactory,
                pipController: pipController,
                isMeteredNetwork: () => false,
                now: _fixedNow,
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));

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
        await _emitNativePipEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        // Dart video_player pauses while native AVPlayer drives iOS PiP.
        expect(player.isPlaying, isFalse);

        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        final renewalGate = playbackGate = Completer<void>();
        await _emitNativePipEvent(tester, {
          'event': 'failed',
          'inPipWindow': false,
          'positionMs': 30000,
          'authError': true,
        });
        await tester.pump();
        expect(playbackRequests, 2);
        await _emitNativePipEvent(tester, {
          'event': 'stopped',
          'inPipWindow': false,
          'positionMs': 30000,
          'isPlaying': false,
        });
        playbackGate = null;
        renewalGate.complete();
        await tester.pump();
        await tester.pump();
        expect(hlsFactory.created, hasLength(1));

        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
        await tester.pump();
        expect(hlsFactory.created, hasLength(2));
        final replacement = hlsFactory.created.last;
        expect(replacement.uri.path, contains('synthetic-ticket-2'));
        expect(replacement.isPlaying, isFalse);
        expect(playbackRequests, 2);
      },
    );

    testWidgets(
      'seeking back in iOS PiP while the next recording window loads keeps the current window',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final peerFactory = _PipFakePeerFactory();
        final hlsFactory = _PipFakeHlsFactory();
        final calls = <MethodCall>[];
        var playbackRequests = 0;
        Completer<void>? playbackGate;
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

        final blockStart = _fixedNow.subtract(const Duration(minutes: 15));
        final blockEnd = _fixedNow.subtract(const Duration(minutes: 5));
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
          if (path == '/api/mobile/v1/cameras/$_camId/playback') {
            playbackRequests++;
            final body =
                jsonDecode(utf8.decode(req.body!)) as Map<String, Object?>;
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
            final gate = playbackGate;
            return gate == null ? response : gate.future.then((_) => response);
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
                peerFactory: peerFactory,
                hlsPlayerFactory: hlsFactory,
                pipController: pipController,
                isMeteredNetwork: () => false,
                now: _fixedNow,
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));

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
        await _emitNativePipEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        // Dart video_player pauses while native AVPlayer drives iOS PiP.
        expect(player.isPlaying, isFalse);

        final gate = Completer<void>();
        playbackGate = gate;
        await _emitNativePipEvent(tester, {
          'event': 'ended',
          'inPipWindow': false,
          'positionMs': const Duration(minutes: 10).inMilliseconds,
          'isPlaying': false,
        });
        await tester.pump();
        expect(playbackRequests, 2);
        await _emitNativePipEvent(tester, {
          'event': 'progress',
          'inPipWindow': false,
          'positionMs': const Duration(minutes: 9).inMilliseconds,
          'isPlaying': true,
        });
        playbackGate = null;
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
      },
    );

    testWidgets(
      'selecting a recording during iOS PiP does not hand the previous recording position or pause to the new selection',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final peerFactory = _PipFakePeerFactory();
        final hlsFactory = _PipFakeHlsFactory();
        final calls = <MethodCall>[];
        var playbackRequests = 0;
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

        final blockStart = _fixedNow.subtract(const Duration(minutes: 15));
        final blockEnd = _fixedNow.subtract(const Duration(minutes: 5));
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
          if (path == '/api/mobile/v1/cameras/$_camId/playback') {
            playbackRequests++;
            final body =
                jsonDecode(utf8.decode(req.body!)) as Map<String, Object?>;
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
            return response;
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
                peerFactory: peerFactory,
                hlsPlayerFactory: hlsFactory,
                pipController: pipController,
                isMeteredNetwork: () => false,
                now: _fixedNow,
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));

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
        await _emitNativePipEvent(tester, {
          'event': 'active',
          'inPipWindow': false,
        });
        // Dart video_player pauses while native AVPlayer drives iOS PiP.
        expect(player.isPlaying, isFalse);

        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(hlsFactory.created, hasLength(2));
        final selected = hlsFactory.created.last;
        expect(selected.isPlaying, isTrue);

        await _emitNativePipEvent(tester, {
          'event': 'stopped',
          'inPipWindow': false,
          'positionMs': 140000,
          'isPlaying': true,
        });
        await tester.pump();
        expect(selected.seeks, isEmpty);
        expect(selected.isPlaying, isTrue);
      },
    );

    testWidgets(
      'Android in-window PiP keeps recorded playback across window rollover and a dismissed PiP never restarts a background player',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final peerFactory = _PipFakePeerFactory();
        final hlsFactory = _PipFakeHlsFactory();
        final calls = <MethodCall>[];
        var playbackRequests = 0;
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

        final blockStart = _fixedNow.subtract(const Duration(minutes: 15));
        final blockEnd = _fixedNow.subtract(const Duration(minutes: 5));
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
            theme: buildShiftTheme(Brightness.light, TargetPlatform.android),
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
                peerFactory: peerFactory,
                hlsPlayerFactory: hlsFactory,
                pipController: pipController,
                isMeteredNetwork: () => false,
                now: _fixedNow,
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));

        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = hlsFactory.created.single;
        expect(player.isPlaying, isTrue);

        await _emitNativePipEvent(tester, {
          'event': 'active',
          'inPipWindow': true,
        });
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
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
        expect(playbackRequests, 2);
        expect(hlsFactory.created, hasLength(2));
        final nextPlayer = hlsFactory.created.last;
        expect(nextPlayer.isInitialized, isFalse);
        expect(calls.where((c) => c.method == 'exitPiP'), isEmpty);
        expect(pipController.isPipActive, isTrue);

        // The PiP window is dismissed while the app stays in the background,
        // before the replacement finishes initializing.
        await _emitNativePipEvent(tester, {'event': 'stopped'});
        nextPlayer.initGate!.complete();
        await tester.pump();
        await tester.pump();
        expect(nextPlayer.isInitialized, isTrue);
        expect(nextPlayer.isPlaying, isFalse);
      },
    );

    testWidgets(
      'seeking back while the next recording window loads keeps the current window',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final peerFactory = _PipFakePeerFactory();
        final hlsFactory = _PipFakeHlsFactory();
        final calls = <MethodCall>[];
        var playbackRequests = 0;
        Completer<void>? playbackGate;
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

        final blockStart = _fixedNow.subtract(const Duration(minutes: 15));
        final blockEnd = _fixedNow.subtract(const Duration(minutes: 5));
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
          if (path == '/api/mobile/v1/cameras/$_camId/playback') {
            playbackRequests++;
            final body =
                jsonDecode(utf8.decode(req.body!)) as Map<String, Object?>;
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
            final gate = playbackGate;
            return gate == null ? response : gate.future.then((_) => response);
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
            theme: buildShiftTheme(Brightness.light, TargetPlatform.android),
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
                peerFactory: peerFactory,
                hlsPlayerFactory: hlsFactory,
                pipController: pipController,
                isMeteredNetwork: () => false,
                now: _fixedNow,
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));

        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = hlsFactory.created.single;
        expect(player.isPlaying, isTrue);

        // Playback reaches the end of the window while the next window is
        // still loading, and the operator seeks back before it arrives.
        final gate = Completer<void>();
        playbackGate = gate;
        player
          ..totalDuration = const Duration(minutes: 10)
          ..currentPosition = const Duration(minutes: 10)
          ..playing = false;
        player.onStateChanged!();
        await tester.pump();
        expect(playbackRequests, 2);
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_back_10_button')),
        );
        await tester.pump();
        playbackGate = null;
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
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final peerFactory = _PipFakePeerFactory();
        final hlsFactory = _PipFakeHlsFactory();
        final calls = <MethodCall>[];
        var playbackRequests = 0;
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

        final blockStart = _fixedNow.subtract(const Duration(minutes: 15));
        final blockEnd = _fixedNow.subtract(const Duration(minutes: 5));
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
            theme: buildShiftTheme(Brightness.light, TargetPlatform.android),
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
                peerFactory: peerFactory,
                hlsPlayerFactory: hlsFactory,
                pipController: pipController,
                isMeteredNetwork: () => false,
                now: _fixedNow,
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));

        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final player = hlsFactory.created.single;
        expect(player.isPlaying, isTrue);

        await _emitNativePipEvent(tester, {
          'event': 'active',
          'inPipWindow': true,
        });
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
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
        expect(playbackRequests, 2);
        expect(hlsFactory.created, hasLength(2));
        final nextPlayer = hlsFactory.created.last;
        expect(nextPlayer.isInitialized, isFalse);
        expect(calls.where((c) => c.method == 'exitPiP'), isEmpty);
        expect(pipController.isPipActive, isTrue);

        await _emitNativePipEvent(tester, {'event': 'restored'});
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        nextPlayer.initGate!.complete();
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

        final hangingClose = Completer<MobileHttpResponse>();
        final httpClient = _FakeHttpClient((req) {
          final path = req.uri.path;
          if (req.method == 'DELETE' || path.endsWith('/close')) {
            return hangingClose.future;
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

        peerFactory.created.first.onConnectionState?.call('closed');
        await tester.pump();

        expect(peerFactory.created.first.disposed, isTrue);
        expect(pipController.isPipActiveOrEntering, isFalse);
        expect(calls.where((c) => c.method == 'exitPiP'), hasLength(1));
        expect(hangingClose.isCompleted, isFalse);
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
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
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
