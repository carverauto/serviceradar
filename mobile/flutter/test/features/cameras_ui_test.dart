import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/features/cameras/cameras.dart';
import 'package:serviceradar_mobile/features/cameras/camera_controls.dart';
import 'package:serviceradar_mobile/features/cameras/camera_fullscreen_page.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';
import 'package:serviceradar_mobile/widgets/shift_chrome.dart';

// 1x1 transparent PNG (synthetic fixture for real Image.memory decoding).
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

const _cam1Id = '00000000-0000-4000-8000-000000000001';
const _cam2Id = '00000000-0000-4000-8000-000000000002';
const _cam3Id = '00000000-0000-4000-8000-000000000003';
const _relay1Id = '00000000-0000-4000-8000-000000000101';
const _viewer1Id = '00000000-0000-4000-8000-000000000201';
final _baseUri = Uri.parse('https://cameras.example.com');
final _fixedNow = DateTime.utc(2026, 6, 15, 14, 30, 0);

class _FakeAuth implements ApiAuth {
  @override
  Future<T> run<T>(Future<T> Function(String accessToken) action) =>
      action('synthetic-token');
}

class _FakeHttpClient implements MobileHttpClient {
  _FakeHttpClient(this._handler);

  final FutureOr<MobileHttpResponse> Function(MobileHttpRequest request)
  _handler;
  final List<MobileHttpRequest> requests = [];

  @override
  Future<MobileHttpResponse> send(MobileHttpRequest request) async {
    requests.add(request);
    return _handler(request);
  }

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

Map<String, Object?> _camJson(
  String id,
  String name, {
  String status = 'available',
  String vendor = 'ExampleCam',
  String site = 'North campus',
  String? lastEventType,
}) => {
  'id': id,
  'display_name': name,
  'availability_status': status,
  'vendor': vendor,
  'site': site,
  'last_event_type': ?lastEventType,
  'stream_profiles': [
    {'id': 'prof-$id', 'profile_name': 'main'},
  ],
};

class _FakeWebRtcPeer implements CameraWebRtcPeer {
  _FakeWebRtcPeer();

  bool disposed = false;
  void Function(String)? onConnectionState;
  void Function()? onFirstFrame;
  void Function()? onAudioTrack;
  final List<bool> audioMutedCalls = [];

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
    audioMutedCalls.add(muted);
  }

  @override
  Widget buildVideoView({BoxFit fit = BoxFit.contain}) =>
      const ColoredBox(key: ValueKey('fake_webrtc_video'), color: Colors.black);

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

class _FakeWebRtcPeerFactory implements CameraWebRtcPeerFactory {
  _FakeWebRtcPeerFactory();

  final List<_FakeWebRtcPeer> created = [];

  @override
  Future<CameraWebRtcPeer> create() async {
    final peer = _FakeWebRtcPeer();
    created.add(peer);
    return peer;
  }
}

class _FakeHlsPlayer implements CameraHlsPlayer {
  _FakeHlsPlayer(this.uri);

  final Uri uri;
  bool initialized = false;
  bool playing = false;
  bool disposed = false;
  Duration currentPosition = const Duration(seconds: 20);
  final Duration totalDuration = const Duration(minutes: 5);
  final List<Duration> seeks = [];

  @override
  VoidCallback? onStateChanged;

  @override
  Future<void> initialize() async {
    initialized = true;
    onStateChanged?.call();
  }

  @override
  Future<void> play() async {
    playing = true;
    onStateChanged?.call();
  }

  @override
  Future<void> pause() async {
    playing = false;
    onStateChanged?.call();
  }

  @override
  Future<void> seekTo(Duration position) async {
    currentPosition = position < Duration.zero ? Duration.zero : position;
    seeks.add(currentPosition);
    onStateChanged?.call();
  }

  @override
  Duration get position => currentPosition;

  @override
  Duration get duration => totalDuration;

  @override
  double? get aspectRatio => 16 / 9;

  @override
  bool get isPlaying => playing;

  @override
  bool get isInitialized => initialized;

  @override
  bool get hasError => false;

  @override
  bool get isAuthError => false;

  @override
  String? get errorDescription => null;

  @override
  Widget buildView({BoxFit fit = BoxFit.contain}) =>
      const ColoredBox(key: ValueKey('fake_hls_video'), color: Colors.blueGrey);

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

class _FakeHlsPlayerFactory implements CameraHlsPlayerFactory {
  final List<_FakeHlsPlayer> created = [];

  @override
  CameraHlsPlayer create(Uri playlistUri) {
    final player = _FakeHlsPlayer(playlistUri);
    created.add(player);
    return player;
  }
}

CameraApi _makeApi(_FakeHttpClient client) => CameraApi(
  api: ServiceRadarApi(httpClient: client, now: () => _fixedNow),
  httpClient: client,
  baseUri: _baseUri,
  auth: _FakeAuth(),
  now: () => _fixedNow,
);

Widget _host(Widget child, {Size size = const Size(390, 844)}) => MaterialApp(
  theme: buildShiftTheme(Brightness.light, TargetPlatform.iOS),
  home: MediaQuery(
    data: MediaQueryData(size: size, disableAnimations: true),
    child: child,
  ),
);

BootstrapInfo _bootstrap({
  bool camerasAvailable = true,
  bool liveAvailable = true,
  FeatureUnavailableReason? camerasReason,
  FeatureUnavailableReason? liveReason,
}) => BootstrapInfo(
  apiLevel: 1,
  user: const MobileUser(
    id: 'user-synthetic-1',
    displayName: 'Alex Operator',
    email: 'operator@example.com',
    role: 'admin',
  ),
  permissions: const {'cameras.view'},
  features: {
    'cameras': FeatureStatus(
      id: MobileFeatureId.cameras,
      rawId: 'cameras',
      available: camerasAvailable,
      reason: camerasReason,
    ),
    'camera_live_view': FeatureStatus(
      id: MobileFeatureId.cameraLiveView,
      rawId: 'camera_live_view',
      available: liveAvailable,
      reason: liveReason,
    ),
  },
);

void _usePhoneViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

class _LiveDetailFixture {
  final peerFactory = _FakeWebRtcPeerFactory();
  int relayOpens = 0;
  int relayCloses = 0;
  int viewerCloseRequests = 0;
  Completer<void>? viewerCloseGate;
}

void main() {
  group('CamerasScreen', () {
    testWidgets(
      'renders hero + 2-column grid with decoded snapshots, handles unavailable snapshot, filters, and taps to open detail',
      (tester) async {
        _usePhoneViewport(tester);
        final queries = <String>[];
        final client = _FakeHttpClient((req) {
          if (req.uri.path == '/api/query') {
            final body =
                jsonDecode(utf8.decode(req.body!)) as Map<String, Object?>;
            final q = body['query'] as String;
            queries.add(q);
            if (q.contains('unavailable')) {
              return _json(200, {
                'results': [
                  _camJson(
                    _cam3Id,
                    'West yard',
                    status: 'unavailable',
                    vendor: 'YardVision',
                  ),
                ],
                'pagination': <String, Object?>{},
              });
            }
            return _json(200, {
              'results': [
                _camJson(
                  _cam1Id,
                  'North entrance',
                  vendor: 'ExampleCam',
                  lastEventType: 'motion',
                ),
                _camJson(_cam2Id, 'Loading bay 2', vendor: 'BayOptics'),
                _camJson(
                  _cam3Id,
                  'West yard',
                  status: 'unavailable',
                  vendor: 'YardVision',
                ),
              ],
              'pagination': <String, Object?>{},
            });
          }
          if (req.uri.path == '/api/cameras/$_cam1Id/snapshot' ||
              req.uri.path == '/api/cameras/$_cam2Id/snapshot') {
            return _png(_fixedNow);
          }
          if (req.uri.path == '/api/cameras/$_cam3Id/snapshot') {
            return _json(404, {
              'reason': 'offline',
              'availability_status': 'unavailable',
            });
          }
          return _json(404, {'error': 'not_found'});
        });
        final api = _makeApi(client);
        final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
        addTearDown(queue.dispose);

        CameraSource? opened;
        await tester.pumpWidget(
          _host(
            CamerasScreen(
              api: api,
              snapshotQueue: queue,
              bootstrap: _bootstrap(),
              onOpenCamera: (c) => opened = c,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Cameras'), findsOneWidget);
        expect(find.text('2 of 3 are online.'), findsOneWidget);
        expect(find.text('North entrance'), findsOneWidget);
        expect(find.text('Loading bay 2'), findsOneWidget);
        expect(find.text('West yard'), findsOneWidget);
        expect(find.text('Motion'), findsOneWidget);
        expect(find.text('Camera offline'), findsOneWidget);
        expect(find.byType(Image), findsNWidgets(2));

        // Density toggle switches to 1-column layout without errors.
        await tester.tap(
          find.byKey(const ValueKey<String>('cameras_density_toggle')),
        );
        await tester.pumpAndSettle();
        expect(find.text('North entrance'), findsOneWidget);

        // Open hero camera tile.
        await tester.tap(find.text('North entrance'));
        await tester.pump();
        expect(opened?.id, _cam1Id);

        // Filter sheet queries Offline cameras.
        await tester.tap(
          find.byKey(const ValueKey<String>('cameras_filter_button')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Offline'));
        await tester.tap(find.text('Apply'));
        await tester.pumpAndSettle();
        expect(
          queries.last,
          contains('availability_status:("unavailable","offline",'),
        );
        expect(find.text('West yard'), findsOneWidget);
        expect(find.text('Loading bay 2'), findsNothing);

        // Pull-to-refresh keeps the active filter instead of reloading the
        // unfiltered fleet sample.
        final queriesBeforeRefresh = queries.length;
        await tester.fling(
          find.byType(CustomScrollView).first,
          const Offset(0, 400),
          1000,
        );
        await tester.pumpAndSettle();
        final refreshQueries = queries.sublist(queriesBeforeRefresh);
        expect(refreshQueries, isNotEmpty);
        expect(
          refreshQueries,
          everyElement(contains('availability_status:("unavailable",')),
        );
        expect(find.text('West yard'), findsOneWidget);
        expect(find.text('Loading bay 2'), findsNothing);
      },
    );

    testWidgets(
      'shows graceful unavailable message when bootstrap disables cameras',
      (tester) async {
        final client = _FakeHttpClient((_) => _json(200, {'results': []}));
        final api = _makeApi(client);
        final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
        addTearDown(queue.dispose);

        await tester.pumpWidget(
          _host(
            CamerasScreen(
              api: api,
              snapshotQueue: queue,
              bootstrap: _bootstrap(
                camerasAvailable: false,
                camerasReason: FeatureUnavailableReason.permissionRequired,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Cameras unavailable'), findsOneWidget);
        expect(
          find.text(
            'You do not have permission to view cameras on this installation.',
          ),
          findsOneWidget,
        );
        expect(client.requests, isEmpty);
      },
    );
  });

  group('CameraDetailScreen', () {
    CameraSource makeCamera() => CameraSource.fromJson(
      _camJson(_cam1Id, 'North entrance', site: 'North campus'),
    );

    Map<String, Object?> makeTimelineJson({bool empty = false}) {
      final block1Start = _fixedNow.subtract(const Duration(minutes: 40));
      final block1End = _fixedNow.subtract(const Duration(minutes: 35));
      final gapStart = _fixedNow.subtract(const Duration(minutes: 35));
      final gapEnd = _fixedNow.subtract(const Duration(minutes: 15));
      final block2Start = _fixedNow.subtract(const Duration(minutes: 15));
      final block2End = _fixedNow.subtract(const Duration(minutes: 5));
      return {
        'data': {
          'camera_source_id': _cam1Id,
          'from_us': _fixedNow
              .subtract(const Duration(hours: 2))
              .microsecondsSinceEpoch,
          'to_us': _fixedNow.microsecondsSinceEpoch,
          'blocks': empty
              ? []
              : [
                  {
                    'id': 'blk-1',
                    'recording_block_id': 'rb-1',
                    'camera_source_id': _cam1Id,
                    'timeline_start_us': block1Start.microsecondsSinceEpoch,
                    'timeline_end_us': block1End.microsecondsSinceEpoch,
                    'playable?': true,
                  },
                  {
                    'id': 'blk-2',
                    'recording_block_id': 'rb-2',
                    'camera_source_id': _cam1Id,
                    'timeline_start_us': block2Start.microsecondsSinceEpoch,
                    'timeline_end_us': block2End.microsecondsSinceEpoch,
                    'playable?': true,
                  },
                ],
          'gaps': empty
              ? []
              : [
                  {
                    'id': 'gap-1',
                    'start_us': gapStart.microsecondsSinceEpoch,
                    'end_us': gapEnd.microsecondsSinceEpoch,
                    'reason': 'agent_offline',
                  },
                ],
          'buckets': [],
        },
      };
    }

    testWidgets(
      'shows poster while connecting, transitions to live, plays recording and returns to live, and closes WebRTC on dispose',
      (tester) async {
        _usePhoneViewport(tester);
        final peerFactory = _FakeWebRtcPeerFactory();
        final hlsFactory = _FakeHlsPlayerFactory();
        var closeRelayCalls = 0;
        var closeViewerCalls = 0;
        final thumbnailPaths = <String>[];

        final client = _FakeHttpClient((req) {
          final path = req.uri.path;
          if (path == '/api/cameras/$_cam1Id/snapshot') {
            return _png(_fixedNow);
          }
          if (path == '/api/camera-relay-sessions' && req.method == 'POST') {
            return _json(200, {
              'data': {
                'id': _relay1Id,
                'camera_source_id': _cam1Id,
                'status': 'active',
                'playback_state': 'ready',
                'webrtc_enabled': true,
                'ice_servers': [],
              },
            });
          }
          if (path == '/api/camera-relay-sessions/$_relay1Id/webrtc/session' &&
              req.method == 'POST') {
            return _json(200, {
              'data': {
                'relay_session_id': _relay1Id,
                'viewer_session_id': _viewer1Id,
                'offer_sdp': 'v=0\r\ns=synthetic-offer\r\n',
                'ice_servers': [],
                'remote_ice_candidates': [],
                'ice_gathering_state': 'complete',
              },
            });
          }
          if (path ==
              '/api/camera-relay-sessions/$_relay1Id/webrtc/session/$_viewer1Id/answer') {
            return _json(200, {
              'data': {
                'relay_session_id': _relay1Id,
                'viewer_session_id': _viewer1Id,
                'remote_ice_candidates': [],
                'ice_gathering_state': 'complete',
              },
            });
          }
          if (path ==
                  '/api/camera-relay-sessions/$_relay1Id/webrtc/session/$_viewer1Id' &&
              req.method == 'DELETE') {
            closeViewerCalls++;
            return _json(200, {'ok': true});
          }
          if (path == '/api/camera-relay-sessions/$_relay1Id/close') {
            closeRelayCalls++;
            return _json(200, {
              'data': {
                'id': _relay1Id,
                'camera_source_id': _cam1Id,
                'status': 'closed',
                'playback_state': 'closed',
                'webrtc_enabled': true,
              },
            });
          }
          if (path == '/api/cameras/$_cam1Id/timeline') {
            return _json(200, makeTimelineJson());
          }
          if (path.startsWith(
            '/api/cameras/$_cam1Id/timeline/thumbnails/block/',
          )) {
            thumbnailPaths.add(path);
            return _png(_fixedNow);
          }
          if (path == '/api/mobile/v1/cameras/$_cam1Id/playback') {
            final startUs = _fixedNow
                .subtract(const Duration(minutes: 15))
                .microsecondsSinceEpoch;
            return _json(200, {
              'data': {
                'playlist_path':
                    '/api/mobile/v1/hls/synthetic-ticket/index.m3u8',
                'expires_at': _fixedNow
                    .add(const Duration(minutes: 10))
                    .toIso8601String(),
                'from_us': startUs,
                'to_us': startUs + 10 * 60 * 1000 * 1000,
              },
            });
          }
          return _json(404, {'error': 'not_found'});
        });

        final api = _makeApi(client);
        final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
        addTearDown(queue.dispose);

        await tester.pumpWidget(
          _host(
            CameraDetailScreen(
              pipController: CameraPipController(),
              isMeteredNetwork: () => false,
              camera: makeCamera(),
              api: api,
              snapshotQueue: queue,
              baseUri: _baseUri,
              bootstrap: _bootstrap(),
              liveRegistry: CameraLiveSessionRegistry(),
              peerFactory: peerFactory,
              hlsPlayerFactory: hlsFactory,
              now: _fixedNow,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        // Poster is rendered while connecting; live WebRTC peer not yet connected.
        expect(find.byType(Image), findsWidgets);
        expect(find.text('Connecting'), findsOneWidget);
        expect(peerFactory.created, hasLength(1));

        // Transition peer to connected + first frame.
        peerFactory.created.first.onConnectionState?.call('connected');
        peerFactory.created.first.onFirstFrame?.call();
        await tester.pump();
        expect(find.text('Live'), findsOneWidget);
        expect(find.byKey(const ValueKey('fake_webrtc_video')), findsOneWidget);

        ShiftCircleButton audioButton() => tester.widget<ShiftCircleButton>(
          find.byKey(const ValueKey<String>('camera_audio_toggle_button')),
        );
        // A video-only session offers no audio control.
        expect(audioButton().onPressed, isNull);
        expect(audioButton().icon, Icons.volume_off_rounded);

        // Once an audio track arrives the muted default can be toggled.
        peerFactory.created.first.onAudioTrack?.call();
        await tester.pump();
        expect(audioButton().onPressed, isNotNull);
        expect(audioButton().tooltip, 'Unmute audio');
        audioButton().onPressed!();
        await tester.pump();
        expect(audioButton().icon, Icons.volume_up_rounded);
        expect(audioButton().tooltip, 'Mute audio');
        expect(peerFactory.created.first.audioMutedCalls.last, isFalse);

        // Recordings timeline shows gap + Jump to next and requests block
        // thumbnails by catalog entry id / id (never recording_block_id).
        expect(find.text('Recordings'), findsOneWidget);
        expect(
          thumbnailPaths,
          containsAll([
            '/api/cameras/$_cam1Id/timeline/thumbnails/block/blk-1.jpg',
            '/api/cameras/$_cam1Id/timeline/thumbnails/block/blk-2.jpg',
          ]),
        );
        expect(
          thumbnailPaths.any((p) => p.contains('rb-1') || p.contains('rb-2')),
          isFalse,
        );
        expect(find.text('Not recorded for 20 min'), findsOneWidget);
        expect(find.text('Recorder offline'), findsOneWidget);
        expect(find.text('Jump to next'), findsOneWidget);

        // Tapping a recorded clip stops live WebRTC and switches to Recorded mode.
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(closeViewerCalls, 1);
        expect(closeRelayCalls, 1);
        expect(find.textContaining('Recorded '), findsWidgets);
        expect(find.text('Back to live'), findsOneWidget);
        expect(find.byKey(const ValueKey('fake_hls_video')), findsOneWidget);
        expect(hlsFactory.created, hasLength(1));

        final player = hlsFactory.created.first;
        expect(player.isPlaying, isTrue);

        // Exercise floating transport bar controls.
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_play_pause_button')),
        );
        await tester.pump();
        expect(player.isPlaying, isFalse);

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_forward_10_button')),
        );
        await tester.pump();
        expect(player.seeks.last, const Duration(seconds: 30));

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_back_10_button')),
        );
        await tester.pump();
        expect(player.seeks.last, const Duration(seconds: 20));

        // Back to live disposes HLS player and starts a new live peer.
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_back_to_live_button')),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(player.disposed, isTrue);
        expect(find.text('Back to live'), findsNothing);

        // Disposing screen closes WebRTC cleanly.
        await tester.pumpWidget(_host(const SizedBox.shrink()));
        await tester.pump();
        expect(peerFactory.created.every((p) => p.disposed), isTrue);
      },
    );

    CameraSource makeTwoProfileCamera() => CameraSource.fromJson({
      ..._camJson(_cam1Id, 'North entrance', site: 'North campus'),
      'stream_profiles': [
        {'id': 'prof-low', 'profile_name': 'low'},
        {'id': 'prof-main', 'profile_name': 'main'},
      ],
    });

    Map<String, Object?> decodeBody(MobileHttpRequest req) =>
        (jsonDecode(utf8.decode(req.body!)) as Map).cast<String, Object?>();

    MobileHttpResponse Function(MobileHttpRequest) recordingHandler() {
      return (req) {
        final path = req.uri.path;
        if (path == '/api/cameras/$_cam1Id/snapshot' ||
            path.startsWith('/api/cameras/$_cam1Id/timeline/thumbnails/')) {
          return _png(_fixedNow);
        }
        if (path == '/api/camera-relay-sessions' && req.method == 'POST') {
          return _json(200, {
            'data': {
              'id': _relay1Id,
              'camera_source_id': _cam1Id,
              'status': 'active',
              'playback_state': 'ready',
              'webrtc_enabled': true,
              'ice_servers': [],
            },
          });
        }
        if (path == '/api/camera-relay-sessions/$_relay1Id/webrtc/session' &&
            req.method == 'POST') {
          return _json(200, {
            'data': {
              'relay_session_id': _relay1Id,
              'viewer_session_id': _viewer1Id,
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
              'relay_session_id': _relay1Id,
              'viewer_session_id': _viewer1Id,
              'remote_ice_candidates': [],
              'ice_gathering_state': 'complete',
            },
          });
        }
        if (path == '/api/cameras/$_cam1Id/timeline') {
          return _json(200, makeTimelineJson());
        }
        if (path == '/api/cameras/$_cam1Id/timeline/clips') {
          return _json(404, {'error': 'route_not_found'});
        }
        if (path == '/api/mobile/v1/cameras/$_cam1Id/playback') {
          final body = decodeBody(req);
          final fromUs = body['from_us']! as int;
          return _json(200, {
            'data': {
              'playlist_path': '/api/mobile/v1/hls/ticket-$fromUs/index.m3u8',
              'expires_at': _fixedNow
                  .add(const Duration(minutes: 10))
                  .toIso8601String(),
              'from_us': fromUs,
              'to_us': body['to_us'],
            },
          });
        }
        return _json(200, {'ok': true});
      };
    }

    testWidgets(
      'recorded playback uses one profile, continues into the prefetched window, and stops on day change',
      (tester) async {
        _usePhoneViewport(tester);
        final hlsFactory = _FakeHlsPlayerFactory();
        final client = _FakeHttpClient(recordingHandler());
        final api = _makeApi(client);
        final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
        addTearDown(queue.dispose);

        await tester.pumpWidget(
          _host(
            CameraDetailScreen(
              pipController: CameraPipController(),
              camera: makeTwoProfileCamera(),
              api: api,
              snapshotQueue: queue,
              baseUri: _baseUri,
              bootstrap: _bootstrap(),
              liveRegistry: CameraLiveSessionRegistry(),
              peerFactory: _FakeWebRtcPeerFactory(),
              hlsPlayerFactory: hlsFactory,
              isMeteredNetwork: () => false,
              now: _fixedNow,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));

        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(hlsFactory.created, hasLength(1));
        final first = hlsFactory.created.first;

        first.currentPosition = const Duration(minutes: 9, seconds: 30);
        first.onStateChanged?.call();
        await tester.pump(const Duration(milliseconds: 50));

        final playbackRequests = client.requests
            .where((r) => r.uri.path.endsWith('/playback'))
            .toList();
        expect(playbackRequests, hasLength(2));
        final timelineRequest = client.requests.firstWhere(
          (r) => r.uri.path == '/api/cameras/$_cam1Id/timeline',
        );
        expect(
          timelineRequest.uri.queryParameters['stream_profile_id'],
          'prof-main',
        );
        for (final req in playbackRequests) {
          expect(decodeBody(req)['stream_profile_id'], 'prof-main');
        }

        first.playing = false;
        first.currentPosition = first.totalDuration;
        first.onStateChanged?.call();
        await tester.pump(const Duration(milliseconds: 50));

        expect(first.disposed, isTrue);
        expect(hlsFactory.created, hasLength(2));
        final second = hlsFactory.created[1];
        expect(
          second.uri.path,
          '/api/mobile/v1/hls/ticket-${decodeBody(playbackRequests[1])['from_us']}/index.m3u8',
        );
        expect(second.isPlaying, isTrue);

        await tester.tap(find.byTooltip('Select recording day'));
        await tester.pumpAndSettle(const Duration(milliseconds: 50));
        await tester.tap(find.text('Yesterday').last);
        await tester.pump(const Duration(milliseconds: 50));

        expect(second.disposed, isTrue);
        expect(find.byKey(const ValueKey('fake_hls_video')), findsNothing);

        await tester.pumpWidget(_host(const SizedBox.shrink()));
        await tester.pump();
      },
    );

    Widget recordingScreen(
      CameraApi api,
      CameraSnapshotQueue queue,
      _FakeHlsPlayerFactory hlsFactory,
    ) => _host(
      CameraDetailScreen(
        pipController: CameraPipController(),
        camera: makeTwoProfileCamera(),
        api: api,
        snapshotQueue: queue,
        baseUri: _baseUri,
        bootstrap: _bootstrap(),
        liveRegistry: CameraLiveSessionRegistry(),
        peerFactory: _FakeWebRtcPeerFactory(),
        hlsPlayerFactory: hlsFactory,
        isMeteredNetwork: () => false,
        now: _fixedNow,
      ),
    );

    testWidgets(
      'returning to live while a recording request is pending never starts HLS',
      (tester) async {
        _usePhoneViewport(tester);
        final hlsFactory = _FakeHlsPlayerFactory();
        final playbackGate = Completer<void>();
        final base = recordingHandler();
        final client = _FakeHttpClient((req) async {
          if (req.uri.path.endsWith('/playback')) await playbackGate.future;
          return base(req);
        });
        final api = _makeApi(client);
        final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
        addTearDown(queue.dispose);

        await tester.pumpWidget(recordingScreen(api, queue, hlsFactory));
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));

        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump(const Duration(milliseconds: 50));
        expect(
          client.requests.where((r) => r.uri.path.endsWith('/playback')),
          hasLength(1),
        );

        await tester.tap(find.text('Back to live'));
        await tester.pump(const Duration(milliseconds: 50));
        playbackGate.complete();
        await tester.pump(const Duration(milliseconds: 50));
        await tester.pump(const Duration(milliseconds: 50));

        expect(hlsFactory.created, isEmpty);
        expect(find.byKey(const ValueKey('fake_hls_video')), findsNothing);
        expect(find.text('Back to live'), findsNothing);

        await tester.pumpWidget(_host(const SizedBox.shrink()));
        await tester.pump();
      },
    );

    testWidgets('a failed clip switch stops the clip that was playing', (
      tester,
    ) async {
      _usePhoneViewport(tester);
      final hlsFactory = _FakeHlsPlayerFactory();
      final base = recordingHandler();
      var playbackCalls = 0;
      final client = _FakeHttpClient((req) {
        if (req.uri.path.endsWith('/playback') && ++playbackCalls > 1) {
          return _json(403, {'error': 'forbidden'});
        }
        return base(req);
      });
      final api = _makeApi(client);
      final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
      addTearDown(queue.dispose);

      await tester.pumpWidget(recordingScreen(api, queue, hlsFactory));
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));

      await tester.tap(find.text('Recorded, 10 min'));
      await tester.pump(const Duration(milliseconds: 50));
      expect(hlsFactory.created, hasLength(1));
      final first = hlsFactory.created.first;
      expect(first.isPlaying, isTrue);

      await tester.scrollUntilVisible(
        find.text('Recorded, 5 min'),
        120,
        scrollable: find
            .descendant(
              of: find.byType(CameraRecordingsTimeline),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.text('Recorded, 5 min'));
      await tester.pump(const Duration(milliseconds: 50));

      expect(playbackCalls, 2);
      expect(first.disposed, isTrue);
      expect(hlsFactory.created, hasLength(1));
      expect(find.byKey(const ValueKey('fake_hls_video')), findsNothing);

      await tester.pumpWidget(_host(const SizedBox.shrink()));
      await tester.pump();
    });

    testWidgets(
      'changing recording day to a failing day clears old blocks and shows retry error',
      (tester) async {
        _usePhoneViewport(tester);
        final hlsFactory = _FakeHlsPlayerFactory();
        final base = recordingHandler();
        final todayLocal = _fixedNow.toLocal();
        final todayStartUs = DateTime(
          todayLocal.year,
          todayLocal.month,
          todayLocal.day,
        ).toUtc().microsecondsSinceEpoch;
        var yesterdayTimelineRequests = 0;

        final client = _FakeHttpClient((req) {
          if (req.uri.path == '/api/cameras/$_cam1Id/timeline') {
            final fromUs = int.parse(req.uri.queryParameters['from_us'] ?? '0');
            if (fromUs != todayStartUs) {
              yesterdayTimelineRequests++;
              return _json(503, {'error': 'temporary'});
            }
          }
          return base(req);
        });
        final api = _makeApi(client);
        final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
        addTearDown(queue.dispose);

        await tester.pumpWidget(recordingScreen(api, queue, hlsFactory));
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));
        expect(find.text('Recorded, 10 min'), findsOneWidget);

        await tester.tap(find.byTooltip('Select recording day'));
        await tester.pumpAndSettle(const Duration(milliseconds: 50));
        await tester.tap(find.text('Yesterday').last);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(yesterdayTimelineRequests, 1);
        expect(find.text('Recorded, 10 min'), findsNothing);
        expect(find.text('Could not load recordings'), findsOneWidget);

        await tester.ensureVisible(find.text('Try again'));
        await tester.pump();
        await tester.tap(find.text('Try again'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(yesterdayTimelineRequests, 2);

        await tester.pumpWidget(_host(const SizedBox.shrink()));
        await tester.pump();
      },
    );

    testWidgets(
      'selecting a second clip while the first awaits live teardown discards the first selection',
      (tester) async {
        _usePhoneViewport(tester);
        final hlsFactory = _FakeHlsPlayerFactory();
        final teardownGate = Completer<void>();
        final base = recordingHandler();
        final client = _FakeHttpClient((req) async {
          if (req.method == 'DELETE' &&
              req.uri.path.contains('/webrtc/session/')) {
            await teardownGate.future;
          }
          return base(req);
        });
        final api = _makeApi(client);
        final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
        addTearDown(queue.dispose);

        await tester.pumpWidget(recordingScreen(api, queue, hlsFactory));
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));

        final expectedSecondFromUs = _fixedNow
            .subtract(const Duration(minutes: 40))
            .microsecondsSinceEpoch;

        // Tap clip A while live; teardown hangs on DELETE /webrtc/session.
        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump(const Duration(milliseconds: 20));
        expect(
          client.requests.where((r) => r.uri.path.endsWith('/playback')),
          isEmpty,
        );

        // Tap clip B while clip A is still awaiting teardown.
        await tester.scrollUntilVisible(
          find.text('Recorded, 5 min'),
          120,
          scrollable: find
              .descendant(
                of: find.byType(CameraRecordingsTimeline),
                matching: find.byType(Scrollable),
              )
              .first,
        );
        await tester.pump(const Duration(milliseconds: 20));
        await tester.tap(find.text('Recorded, 5 min'));
        await tester.pump(const Duration(milliseconds: 20));

        // Release clip A's teardown gate; only clip B should request playback.
        teardownGate.complete();
        await tester.pump(const Duration(milliseconds: 50));
        await tester.pump(const Duration(milliseconds: 50));

        final playbackRequests = client.requests
            .where((r) => r.uri.path.endsWith('/playback'))
            .toList();
        expect(playbackRequests, hasLength(1));
        expect(
          decodeBody(playbackRequests.single)['from_us'],
          expectedSecondFromUs,
        );
        expect(hlsFactory.created, hasLength(1));

        await tester.pumpWidget(_host(const SizedBox.shrink()));
        await tester.pump();
      },
    );

    testWidgets(
      'changing day while entering recorded mode discards the pending clip selection',
      (tester) async {
        _usePhoneViewport(tester);
        final hlsFactory = _FakeHlsPlayerFactory();
        final teardownGate = Completer<void>();
        final base = recordingHandler();
        final client = _FakeHttpClient((req) async {
          if (req.method == 'DELETE' &&
              req.uri.path.contains('/webrtc/session/')) {
            await teardownGate.future;
          }
          return base(req);
        });
        final api = _makeApi(client);
        final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
        addTearDown(queue.dispose);

        await tester.pumpWidget(recordingScreen(api, queue, hlsFactory));
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));

        await tester.tap(find.text('Recorded, 10 min'));
        await tester.pump(const Duration(milliseconds: 20));

        await tester.tap(find.byTooltip('Select recording day'));
        await tester.pumpAndSettle(const Duration(milliseconds: 50));
        await tester.tap(find.text('Yesterday').last);
        await tester.pump(const Duration(milliseconds: 20));

        teardownGate.complete();
        await tester.pump(const Duration(milliseconds: 50));
        await tester.pump(const Duration(milliseconds: 50));

        expect(
          client.requests.where((r) => r.uri.path.endsWith('/playback')),
          isEmpty,
        );
        expect(hlsFactory.created, isEmpty);

        await tester.pumpWidget(_host(const SizedBox.shrink()));
        await tester.pump();
      },
    );

    testWidgets(
      'advancing playback across contiguous 1-minute blocks updates timeline highlight and Next target',
      (tester) async {
        _usePhoneViewport(tester);
        final hlsFactory = _FakeHlsPlayerFactory();
        final base = recordingHandler();
        final windowStart = _fixedNow.subtract(const Duration(minutes: 10));
        final blocks = [
          for (var i = 0; i < 6; i++)
            {
              'id': 'blk-$i',
              'recording_block_id': 'rb-$i',
              'camera_source_id': _cam1Id,
              'timeline_start_us': windowStart
                  .add(Duration(minutes: i))
                  .microsecondsSinceEpoch,
              'timeline_end_us': windowStart
                  .add(Duration(minutes: i + 1))
                  .microsecondsSinceEpoch,
              'playable?': true,
            },
        ];

        final client = _FakeHttpClient((req) {
          if (req.uri.path == '/api/cameras/$_cam1Id/timeline') {
            return _json(200, {
              'data': {
                'camera_source_id': _cam1Id,
                'from_us': _fixedNow
                    .subtract(const Duration(hours: 2))
                    .microsecondsSinceEpoch,
                'to_us': _fixedNow.microsecondsSinceEpoch,
                'blocks': blocks,
                'gaps': <Object>[],
                'buckets': <Object>[],
              },
            });
          }
          return base(req);
        });
        final api = _makeApi(client);
        final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
        addTearDown(queue.dispose);

        await tester.pumpWidget(recordingScreen(api, queue, hlsFactory));
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));

        Finder blockSemantics(int index, {required bool playing}) {
          final time = DateFormat('HH:mm')
              .format(windowStart.add(Duration(minutes: index)).toLocal());
          final expected =
              'Recording at $time, 1 min${playing ? ', playing' : ''}';
          return find.byWidgetPredicate(
            (w) => w is Semantics && w.properties.label == expected,
          );
        }

        // Start playback at block 0 (oldest block, at bottom of timeline).
        final b0Finder = blockSemantics(0, playing: false);
        final timelineScrollable = find
            .descendant(
              of: find.byType(CameraRecordingsTimeline),
              matching: find.byType(Scrollable),
            )
            .first;
        await tester.scrollUntilVisible(
          b0Finder,
          120,
          scrollable: timelineScrollable,
        );
        await tester.pump(const Duration(milliseconds: 20));
        await tester.tap(b0Finder);
        await tester.pump(const Duration(milliseconds: 50));

        expect(hlsFactory.created, hasLength(1));
        final player = hlsFactory.created.first;

        // Advance playback into block 3 and verify highlight moved.
        player.currentPosition = const Duration(minutes: 3, seconds: 5);
        player.onStateChanged?.call();
        await tester.pump(const Duration(milliseconds: 50));

        final b3PlayingFinder = blockSemantics(3, playing: true);
        await tester.scrollUntilVisible(
          b3PlayingFinder,
          -120,
          scrollable: timelineScrollable,
        );
        expect(b3PlayingFinder, findsOneWidget);
        expect(blockSemantics(0, playing: true), findsNothing);

        // Next jumps to block 4 (not block 1).
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_next_block_button')),
        );
        await tester.pump(const Duration(milliseconds: 50));

        final playbackRequests = client.requests
            .where((r) => r.uri.path.endsWith('/playback'))
            .toList();
        expect(playbackRequests, hasLength(2));
        expect(
          decodeBody(playbackRequests.last)['from_us'],
          windowStart.add(const Duration(minutes: 4)).microsecondsSinceEpoch,
        );

        await tester.pumpWidget(_host(const SizedBox.shrink()));
        await tester.pump();
      },
    );

    testWidgets('picks the high profile only on unmetered networks', (
      tester,
    ) async {
      _usePhoneViewport(tester);
      Future<Map<String, Object?>> openBody({required bool metered}) async {
        final client = _FakeHttpClient(recordingHandler());
        final api = _makeApi(client);
        final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
        await tester.pumpWidget(
          _host(
            CameraDetailScreen(
              pipController: CameraPipController(),
              key: ValueKey<bool>(metered),
              camera: makeTwoProfileCamera(),
              api: api,
              snapshotQueue: queue,
              baseUri: _baseUri,
              bootstrap: _bootstrap(),
              liveRegistry: CameraLiveSessionRegistry(),
              peerFactory: _FakeWebRtcPeerFactory(),
              hlsPlayerFactory: _FakeHlsPlayerFactory(),
              isMeteredNetwork: () => metered,
              now: _fixedNow,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));
        await tester.pumpWidget(_host(const SizedBox.shrink()));
        await tester.pump();
        queue.dispose();
        return decodeBody(
          client.requests.firstWhere(
            (r) =>
                r.method == 'POST' &&
                r.uri.path == '/api/camera-relay-sessions',
          ),
        );
      }

      final unmetered = await openBody(metered: false);
      expect(unmetered['stream_profile_id'], 'prof-main');
      expect(unmetered.containsKey('tile'), isFalse);

      final metered = await openBody(metered: true);
      expect(metered.containsKey('stream_profile_id'), isFalse);
      expect(metered['tile'], {'width': 640, 'height': 360});
    });

    testWidgets(
      'shows live-off message and does not open relay when bootstrap disables live view',
      (tester) async {
        _usePhoneViewport(tester);
        final client = _FakeHttpClient((req) {
          if (req.uri.path == '/api/cameras/$_cam1Id/snapshot') {
            return _png(_fixedNow);
          }
          if (req.uri.path == '/api/cameras/$_cam1Id/timeline') {
            return _json(200, makeTimelineJson(empty: true));
          }
          return _json(404, {'error': 'not_found'});
        });
        final api = _makeApi(client);
        final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
        addTearDown(queue.dispose);

        await tester.pumpWidget(
          _host(
            CameraDetailScreen(
              pipController: CameraPipController(),
              isMeteredNetwork: () => false,
              camera: makeCamera(),
              api: api,
              snapshotQueue: queue,
              baseUri: _baseUri,
              bootstrap: _bootstrap(
                liveAvailable: false,
                liveReason: FeatureUnavailableReason.webrtcDisabled,
              ),
              liveRegistry: CameraLiveSessionRegistry(),
              now: _fixedNow,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text(liveOffMessage), findsOneWidget);
        expect(
          client.requests.any(
            (r) => r.uri.path == '/api/camera-relay-sessions',
          ),
          isFalse,
        );
      },
    );

    testWidgets('hides Recordings section when timeline returns 403', (
      tester,
    ) async {
      _usePhoneViewport(tester);
      final client = _FakeHttpClient((req) {
        if (req.uri.path == '/api/cameras/$_cam1Id/snapshot') {
          return _png(_fixedNow);
        }
        if (req.uri.path == '/api/cameras/$_cam1Id/timeline') {
          return _json(403, {'error': 'forbidden'});
        }
        if (req.uri.path == '/api/camera-relay-sessions' &&
            req.method == 'POST') {
          return _json(200, {
            'data': {
              'id': _relay1Id,
              'camera_source_id': _cam1Id,
              'status': 'active',
              'playback_state': 'ready',
              'webrtc_enabled': false,
            },
          });
        }
        if (req.uri.path == '/api/camera-relay-sessions/$_relay1Id/close') {
          return _json(200, {
            'data': {
              'id': _relay1Id,
              'camera_source_id': _cam1Id,
              'status': 'closed',
              'playback_state': 'closed',
              'webrtc_enabled': false,
            },
          });
        }
        return _json(404, {'error': 'not_found'});
      });
      final api = _makeApi(client);
      final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
      addTearDown(queue.dispose);

      await tester.pumpWidget(
        _host(
          CameraDetailScreen(
            pipController: CameraPipController(),
            isMeteredNetwork: () => false,
            camera: makeCamera(),
            api: api,
            snapshotQueue: queue,
            baseUri: _baseUri,
            bootstrap: _bootstrap(),
            liveRegistry: CameraLiveSessionRegistry(),
            peerFactory: _FakeWebRtcPeerFactory(),
            now: _fixedNow,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text(liveOffMessage), findsOneWidget);
      expect(find.text('Recordings'), findsNothing);
    });

    testWidgets(
      'switches stream quality profile and restarts live relay with stream_profile_id',
      (tester) async {
        _usePhoneViewport(tester);
        final peerFactory = _FakeWebRtcPeerFactory();
        final openBodies = <Map<String, Object?>>[];
        var relaySeq = 0;

        final camera = CameraSource.fromJson({
          'id': _cam1Id,
          'display_name': 'North entrance',
          'availability_status': 'available',
          'stream_profiles': [
            {'id': 'prof-high', 'profile_name': 'main', 'codec_hint': 'h264'},
            {'id': 'prof-low', 'profile_name': 'sub', 'codec_hint': 'h264'},
          ],
        });

        final client = _FakeHttpClient((req) {
          final path = req.uri.path;
          if (path == '/api/cameras/$_cam1Id/snapshot') return _png(_fixedNow);
          if (path == '/api/camera-relay-sessions' && req.method == 'POST') {
            openBodies.add(
              Map<String, Object?>.from(
                jsonDecode(utf8.decode(req.body!)) as Map,
              ),
            );
            final id = 'relay-${++relaySeq}';
            return _json(200, {
              'data': {
                'id': id,
                'camera_source_id': _cam1Id,
                'status': 'active',
                'playback_state': 'ready',
                'webrtc_enabled': true,
              },
            });
          }
          if (path.endsWith('/webrtc/session') && req.method == 'POST') {
            final id = path.split('/')[3];
            return _json(200, {
              'data': {
                'relay_session_id': id,
                'viewer_session_id': 'viewer-$id',
                'offer_sdp': 'v=0\r\ns=synthetic-offer\r\n',
                'ice_gathering_state': 'complete',
              },
            });
          }
          if (path.endsWith('/answer')) {
            return _json(200, {
              'data': {'ice_gathering_state': 'complete'},
            });
          }
          if (path.endsWith('/close') || req.method == 'DELETE') {
            return _json(200, {'data': {}});
          }
          if (path == '/api/cameras/$_cam1Id/timeline') {
            return _json(200, makeTimelineJson(empty: true));
          }
          return _json(404, {'error': 'not_found'});
        });

        final api = _makeApi(client);
        final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
        addTearDown(queue.dispose);

        await tester.pumpWidget(
          _host(
            CameraDetailScreen(
              pipController: CameraPipController(),
              isMeteredNetwork: () => false,
              camera: camera,
              api: api,
              snapshotQueue: queue,
              baseUri: _baseUri,
              bootstrap: _bootstrap(),
              liveRegistry: CameraLiveSessionRegistry(),
              peerFactory: peerFactory,
              now: _fixedNow,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.text('Auto'), findsOneWidget);
        expect(openBodies.first, {
          'camera_source_id': _cam1Id,
          'stream_profile_id': 'prof-high',
          'include_webrtc_offer': true,
        });
        expect(openBodies.first.containsKey('tile'), isFalse);

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_quality_button')),
        );
        await tester.pumpAndSettle();

        expect(find.text('Auto (recommended)'), findsOneWidget);
        expect(find.text('High · main'), findsOneWidget);
        expect(find.text('Low · sub'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_quality_option_prof-low')),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.text('Low'), findsOneWidget);
        expect(openBodies.last, {
          'camera_source_id': _cam1Id,
          'stream_profile_id': 'prof-low',
          'include_webrtc_offer': true,
        });
        expect(openBodies.last.containsKey('tile'), isFalse);

        await tester.pumpWidget(_host(const SizedBox.shrink()));
        await tester.pump();
      },
    );

    testWidgets(
      'opens immersive fullscreen with InteractiveViewer and exits without disconnecting live peer',
      (tester) async {
        _usePhoneViewport(tester);
        final orientationCalls = <List<Object?>>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'SystemChrome.setPreferredOrientations') {
              orientationCalls.add((call.arguments as List).cast<Object?>());
            }
            return null;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          ),
        );
        final peerFactory = _FakeWebRtcPeerFactory();
        var relayOpens = 0;
        var relayCloses = 0;

        final client = _FakeHttpClient((req) {
          final path = req.uri.path;
          if (path == '/api/cameras/$_cam1Id/snapshot') return _png(_fixedNow);
          if (path == '/api/camera-relay-sessions' && req.method == 'POST') {
            relayOpens++;
            return _json(200, {
              'data': {
                'id': _relay1Id,
                'camera_source_id': _cam1Id,
                'status': 'active',
                'playback_state': 'ready',
                'webrtc_enabled': true,
              },
            });
          }
          if (path == '/api/camera-relay-sessions/$_relay1Id/webrtc/session' &&
              req.method == 'POST') {
            return _json(200, {
              'data': {
                'relay_session_id': _relay1Id,
                'viewer_session_id': _viewer1Id,
                'offer_sdp': 'v=0\r\ns=synthetic-offer\r\n',
                'ice_gathering_state': 'complete',
              },
            });
          }
          if (path.endsWith('/answer')) {
            return _json(200, {
              'data': {'ice_gathering_state': 'complete'},
            });
          }
          if (path.endsWith('/close')) {
            relayCloses++;
            return _json(200, {'data': {}});
          }
          if (path == '/api/cameras/$_cam1Id/timeline') {
            return _json(200, makeTimelineJson(empty: true));
          }
          return _json(404, {'error': 'not_found'});
        });

        final api = _makeApi(client);
        final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
        addTearDown(queue.dispose);

        await tester.pumpWidget(
          _host(
            CameraDetailScreen(
              pipController: CameraPipController(),
              isMeteredNetwork: () => false,
              camera: CameraSource.fromJson({
                ..._camJson(_cam1Id, 'North entrance'),
                'ptz_capabilities': {'pan_tilt': true, 'zoom': true},
              }),
              api: api,
              snapshotQueue: queue,
              baseUri: _baseUri,
              bootstrap: _bootstrap(),
              liveRegistry: CameraLiveSessionRegistry(),
              peerFactory: peerFactory,
              now: _fixedNow,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        peerFactory.created.first.onConnectionState?.call('connected');
        peerFactory.created.first.onFirstFrame?.call();
        await tester.pump();

        expect(relayOpens, 1);
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_fullscreen_button')),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey<String>('camera_fullscreen_zoom')),
          findsOneWidget,
        );
        expect(find.byType(InteractiveViewer), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('camera_fullscreen_quality_pill')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('camera_fullscreen_ptz_toggle')),
          findsOneWidget,
        );
        // Only the fullscreen route mounts the video view while open.
        expect(find.byKey(const ValueKey('fake_webrtc_video')), findsOneWidget);
        expect(relayOpens, 1);
        expect(relayCloses, 0);

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_exit_fullscreen_button')),
        );
        await tester.pumpAndSettle();

        expect(relayOpens, 1);
        expect(relayCloses, 0);
        expect(peerFactory.created.first.disposed, isFalse);
        expect(find.byKey(const ValueKey('fake_webrtc_video')), findsOneWidget);
        expect(orientationCalls, hasLength(2));
        expect(orientationCalls.first, isNotEmpty);
        expect(orientationCalls.last, isEmpty);

        await tester.pumpWidget(_host(const SizedBox.shrink()));
        await tester.pump();
      },
    );

    testWidgets(
      'PTZ toggle renders D-pad, Zoom, Presets, sends move/stop/preset, and handles 404 cleanly',
      (tester) async {
        _usePhoneViewport(tester);
        var return404ForPtz = false;
        final ptzCalls = <String>[];

        final ptzCamera = CameraSource.fromJson({
          'id': _cam1Id,
          'display_name': 'Courtyard PTZ',
          'availability_status': 'available',
          'ptz_capabilities': {'pan_tilt': true, 'zoom': true, 'presets': true},
          'stream_profiles': [
            {'id': 'prof-main', 'profile_name': 'main'},
          ],
        });

        final client = _FakeHttpClient((req) {
          final path = req.uri.path;
          if (path.contains('/ptz')) {
            ptzCalls.add('${req.method} $path');
            if (return404ForPtz) {
              return _json(404, {
                'errors': {'detail': 'Not Found'},
              });
            }
            if (req.method == 'GET') {
              return _json(200, {
                'data': {
                  'capabilities': {
                    'pan_tilt': true,
                    'zoom': true,
                    'presets': true,
                  },
                  'presets': [
                    {'id': 'home', 'name': 'Home view'},
                  ],
                  'supported': true,
                },
              });
            }
            return _json(200, {
              'data': {'ok': true},
            });
          }
          if (path == '/api/cameras/$_cam1Id/snapshot') return _png(_fixedNow);
          if (path == '/api/camera-relay-sessions' && req.method == 'POST') {
            return _json(200, {
              'data': {
                'id': _relay1Id,
                'camera_source_id': _cam1Id,
                'status': 'active',
                'playback_state': 'ready',
                'webrtc_enabled': true,
              },
            });
          }
          if (path.endsWith('/webrtc/session') && req.method == 'POST') {
            return _json(200, {
              'data': {
                'relay_session_id': _relay1Id,
                'viewer_session_id': _viewer1Id,
                'offer_sdp': 'v=0\r\ns=synthetic-offer\r\n',
                'ice_gathering_state': 'complete',
              },
            });
          }
          if (path.endsWith('/answer')) {
            return _json(200, {
              'data': {'ice_gathering_state': 'complete'},
            });
          }
          if (path.endsWith('/close') || req.method == 'DELETE') {
            return _json(200, {'data': {}});
          }
          if (path == '/api/cameras/$_cam1Id/timeline') {
            return _json(200, makeTimelineJson(empty: true));
          }
          return _json(404, {'error': 'not_found'});
        });

        final api = _makeApi(client);
        final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
        addTearDown(queue.dispose);

        await tester.pumpWidget(
          _host(
            CameraDetailScreen(
              pipController: CameraPipController(),
              isMeteredNetwork: () => false,
              camera: ptzCamera,
              api: api,
              snapshotQueue: queue,
              baseUri: _baseUri,
              bootstrap: _bootstrap(),
              liveRegistry: CameraLiveSessionRegistry(),
              peerFactory: _FakeWebRtcPeerFactory(),
              now: _fixedNow,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_ptz_toggle_button')),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('camera_ptz_up')), findsOneWidget);
        expect(find.byKey(const ValueKey('camera_ptz_left')), findsOneWidget);
        expect(find.byKey(const ValueKey('camera_ptz_right')), findsOneWidget);
        expect(find.byKey(const ValueKey('camera_ptz_down')), findsOneWidget);
        expect(
          find.byKey(const ValueKey('camera_ptz_zoom_in')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('camera_ptz_zoom_out')),
          findsOneWidget,
        );
        expect(find.text('Home view'), findsOneWidget);

        // Press down sends move, release sends stop.
        final gesture = await tester.startGesture(
          tester.getCenter(find.byKey(const ValueKey('camera_ptz_up'))),
        );
        await tester.pump();
        expect(ptzCalls.any((c) => c.endsWith('/ptz/move')), isTrue);
        await gesture.up();
        await tester.pump();
        expect(ptzCalls.any((c) => c.endsWith('/ptz/stop')), isTrue);

        // Tapping preset sends preset request.
        await tester.tap(find.text('Home view'));
        await tester.pump();
        expect(ptzCalls.any((c) => c.endsWith('/ptz/preset')), isTrue);

        await tester.pumpWidget(_host(const SizedBox.shrink()));
        await tester.pump();

        // Pre-PTZ-API server (404) shows clean update notice.
        return404ForPtz = true;
        await tester.pumpWidget(
          _host(
            CameraDetailScreen(
              pipController: CameraPipController(),
              isMeteredNetwork: () => false,
              camera: ptzCamera,
              api: api,
              snapshotQueue: queue,
              baseUri: _baseUri,
              bootstrap: _bootstrap(),
              liveRegistry: CameraLiveSessionRegistry(),
              peerFactory: _FakeWebRtcPeerFactory(),
              now: _fixedNow,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_ptz_toggle_button')),
        );
        await tester.pumpAndSettle();

        expect(
          find.text(
            'PTZ control from the phone needs a ServiceRadar server update.',
          ),
          findsOneWidget,
        );

        await tester.pumpWidget(_host(const SizedBox.shrink()));
        await tester.pump();
      },
    );

    testWidgets(
      'CameraDetailScreen and fullscreen hide PTZ controls when camera lacks PTZ support',
      (tester) async {
        _usePhoneViewport(tester);
        final fixedCam = CameraSource.fromJson(
          _camJson(_cam1Id, 'Fixed corridor'),
        );
        expect(fixedCam.supportsPtz, isFalse);

        final client = _FakeHttpClient((req) {
          final path = req.uri.path;
          if (path == '/api/cameras/$_cam1Id/snapshot') return _png(_fixedNow);
          if (path == '/api/camera-relay-sessions' && req.method == 'POST') {
            return _json(201, {
              'data': {
                'id': _relay1Id,
                'camera_source_id': _cam1Id,
                'status': 'active',
                'playback_state': 'ready',
                'webrtc_enabled': true,
              },
            });
          }
          if (path == '/api/camera-relay-sessions/$_relay1Id/webrtc/session') {
            return _json(201, {
              'data': {
                'relay_session_id': _relay1Id,
                'viewer_session_id': _viewer1Id,
                'offer_sdp': 'v=0\r\ns=synthetic-offer\r\n',
                'ice_gathering_state': 'complete',
              },
            });
          }
          if (path.endsWith('/answer') ||
              path.endsWith('/close') ||
              req.method == 'DELETE') {
            return _json(200, {
              'data': {'ice_gathering_state': 'complete'},
            });
          }
          if (path == '/api/cameras/$_cam1Id/timeline') {
            return _json(200, makeTimelineJson(empty: true));
          }
          return _json(404, {'error': 'not_found'});
        });

        final api = _makeApi(client);
        final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
        addTearDown(queue.dispose);

        await tester.pumpWidget(
          _host(
            CameraDetailScreen(
              pipController: CameraPipController(),
              isMeteredNetwork: () => false,
              camera: fixedCam,
              api: api,
              snapshotQueue: queue,
              baseUri: _baseUri,
              bootstrap: _bootstrap(),
              liveRegistry: CameraLiveSessionRegistry(),
              peerFactory: _FakeWebRtcPeerFactory(),
              now: _fixedNow,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(
          find.byKey(const ValueKey<String>('camera_ptz_toggle_button')),
          findsNothing,
        );

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_fullscreen_button')),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey<String>('camera_fullscreen_ptz_toggle')),
          findsNothing,
        );

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_exit_fullscreen_button')),
        );
        await tester.pumpAndSettle();
        await tester.pumpWidget(_host(const SizedBox.shrink()));
        await tester.pump();
      },
    );

    testWidgets(
      'CameraDetailScreen and fullscreen dynamically reveal PTZ controls when probe reports support',
      (tester) async {
        _usePhoneViewport(tester);
        var ptzProbeCount = 0;
        final cachedCam = CameraSource.fromJson(
          _camJson(_cam1Id, 'Courtyard cached'),
        );
        expect(cachedCam.ptzCapabilities, isNull);
        expect(cachedCam.supportsPtz, isFalse);

        final client = _FakeHttpClient((req) {
          final path = req.uri.path;
          if (path == '/api/mobile/v1/cameras/$_cam1Id/ptz' &&
              req.method == 'GET') {
            ptzProbeCount++;
            return _json(200, {
              'data': {
                'supported': true,
                'capabilities': {
                  'pan_tilt': true,
                  'zoom': true,
                  'presets': false,
                },
                'presets': <Object>[],
              },
            });
          }
          if (path == '/api/cameras/$_cam1Id/snapshot') return _png(_fixedNow);
          if (path == '/api/camera-relay-sessions' && req.method == 'POST') {
            return _json(201, {
              'data': {
                'id': _relay1Id,
                'camera_source_id': _cam1Id,
                'status': 'active',
                'playback_state': 'ready',
                'webrtc_enabled': true,
              },
            });
          }
          if (path == '/api/camera-relay-sessions/$_relay1Id/webrtc/session') {
            return _json(201, {
              'data': {
                'relay_session_id': _relay1Id,
                'viewer_session_id': _viewer1Id,
                'offer_sdp': 'v=0\r\ns=synthetic-offer\r\n',
                'ice_gathering_state': 'complete',
              },
            });
          }
          if (path.endsWith('/answer') ||
              path.endsWith('/close') ||
              req.method == 'DELETE') {
            return _json(200, {
              'data': {'ice_gathering_state': 'complete'},
            });
          }
          if (path == '/api/cameras/$_cam1Id/timeline') {
            return _json(200, makeTimelineJson(empty: true));
          }
          return _json(404, {'error': 'not_found'});
        });

        final api = _makeApi(client);
        final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
        addTearDown(queue.dispose);

        final peerFactory = _FakeWebRtcPeerFactory();
        await tester.pumpWidget(
          _host(
            CameraDetailScreen(
              pipController: CameraPipController(),
              isMeteredNetwork: () => false,
              camera: cachedCam,
              api: api,
              snapshotQueue: queue,
              baseUri: _baseUri,
              bootstrap: _bootstrap(),
              liveRegistry: CameraLiveSessionRegistry(),
              peerFactory: peerFactory,
              now: _fixedNow,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        // PTZ probing is deferred until live connects (or fallback timer) so
        // it never competes with WebRTC signaling.
        expect(ptzProbeCount, 0);
        peerFactory.created.first.onConnectionState?.call('connected');
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(ptzProbeCount, 1);
        expect(
          find.byKey(const ValueKey<String>('camera_ptz_toggle_button')),
          findsOneWidget,
        );

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_fullscreen_button')),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey<String>('camera_fullscreen_ptz_toggle')),
          findsOneWidget,
        );

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_exit_fullscreen_button')),
        );
        await tester.pumpAndSettle();
        await tester.pumpWidget(_host(const SizedBox.shrink()));
        await tester.pump();
      },
    );

    testWidgets(
      'CameraDetailScreen trusts explicit non-null false ptz_capabilities without probing',
      (tester) async {
        _usePhoneViewport(tester);
        var ptzProbeCount = 0;
        final explicitFixedCam = CameraSource.fromJson({
          ..._camJson(_cam1Id, 'Fixed lobby'),
          'ptz_capabilities': {
            'pan_tilt': false,
            'zoom': false,
            'presets': false,
          },
        });
        expect(explicitFixedCam.ptzCapabilities, isNotNull);
        expect(explicitFixedCam.supportsPtz, isFalse);

        final client = _FakeHttpClient((req) {
          final path = req.uri.path;
          if (path.contains('/ptz')) {
            ptzProbeCount++;
            return _json(200, {
              'data': {
                'supported': true,
                'capabilities': {'pan_tilt': true},
              },
            });
          }
          if (path == '/api/cameras/$_cam1Id/snapshot') return _png(_fixedNow);
          if (path == '/api/camera-relay-sessions' && req.method == 'POST') {
            return _json(201, {
              'data': {
                'id': _relay1Id,
                'camera_source_id': _cam1Id,
                'status': 'active',
                'playback_state': 'ready',
                'webrtc_enabled': true,
              },
            });
          }
          if (path == '/api/camera-relay-sessions/$_relay1Id/webrtc/session') {
            return _json(201, {
              'data': {
                'relay_session_id': _relay1Id,
                'viewer_session_id': _viewer1Id,
                'offer_sdp': 'v=0\r\ns=synthetic-offer\r\n',
                'ice_gathering_state': 'complete',
              },
            });
          }
          if (path.endsWith('/answer') ||
              path.endsWith('/close') ||
              req.method == 'DELETE') {
            return _json(200, {
              'data': {'ice_gathering_state': 'complete'},
            });
          }
          if (path == '/api/cameras/$_cam1Id/timeline') {
            return _json(200, makeTimelineJson(empty: true));
          }
          return _json(404, {'error': 'not_found'});
        });

        final api = _makeApi(client);
        final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
        addTearDown(queue.dispose);

        await tester.pumpWidget(
          _host(
            CameraDetailScreen(
              pipController: CameraPipController(),
              isMeteredNetwork: () => false,
              camera: explicitFixedCam,
              api: api,
              snapshotQueue: queue,
              baseUri: _baseUri,
              bootstrap: _bootstrap(),
              liveRegistry: CameraLiveSessionRegistry(),
              peerFactory: _FakeWebRtcPeerFactory(),
              now: _fixedNow,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(ptzProbeCount, 0);
        expect(
          find.byKey(const ValueKey<String>('camera_ptz_toggle_button')),
          findsNothing,
        );

        await tester.pumpWidget(_host(const SizedBox.shrink()));
        await tester.pump();
      },
    );

    testWidgets('CameraDetailScreen toggles star pin button', (tester) async {
      _usePhoneViewport(tester);
      final cam = CameraSource.fromJson(_camJson(_cam1Id, 'North entrance'));
      final toggles = <bool>[];
      final client = _FakeHttpClient((req) {
        if (req.uri.path == '/api/cameras/$_cam1Id/snapshot') {
          return _png(_fixedNow);
        }
        if (req.uri.path == '/api/cameras/$_cam1Id/timeline') {
          return _json(200, makeTimelineJson(empty: true));
        }
        return _json(404, {'error': 'not_found'});
      });
      final api = _makeApi(client);
      final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
      addTearDown(queue.dispose);

      await tester.pumpWidget(
        _host(
          CameraDetailScreen(
            pipController: CameraPipController(),
            isMeteredNetwork: () => false,
            camera: cam,
            api: api,
            snapshotQueue: queue,
            baseUri: _baseUri,
            bootstrap: _bootstrap(liveAvailable: false),
            now: _fixedNow,
            isStarred: false,
            onToggleStar: toggles.add,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final starBtn = find.byKey(
        const ValueKey<String>('camera_detail_star_button'),
      );
      expect(starBtn, findsOneWidget);
      expect(find.byIcon(Icons.star_border_rounded), findsOneWidget);

      await tester.tap(starBtn);
      await tester.pump();
      expect(toggles, [true]);
      expect(find.byIcon(Icons.star_rounded), findsOneWidget);

      await tester.tap(starBtn);
      await tester.pump();
      expect(toggles, [true, false]);
      expect(find.byIcon(Icons.star_border_rounded), findsOneWidget);

      await tester.pumpWidget(_host(const SizedBox.shrink()));
      await tester.pump();
    });

    Future<_LiveDetailFixture> pumpLiveDetail(WidgetTester tester) async {
      final fixture = _LiveDetailFixture();
      final client = _FakeHttpClient((req) async {
        final path = req.uri.path;
        if (path == '/api/cameras/$_cam1Id/snapshot') return _png(_fixedNow);
        if (path == '/api/camera-relay-sessions' && req.method == 'POST') {
          fixture.relayOpens++;
          return _json(200, {
            'data': {
              'id': _relay1Id,
              'camera_source_id': _cam1Id,
              'status': 'active',
              'playback_state': 'ready',
              'webrtc_enabled': true,
            },
          });
        }
        if (path.endsWith('/webrtc/session') && req.method == 'POST') {
          return _json(200, {
            'data': {
              'relay_session_id': _relay1Id,
              'viewer_session_id': _viewer1Id,
              'offer_sdp': 'v=0\r\ns=synthetic-offer\r\n',
              'ice_gathering_state': 'complete',
            },
          });
        }
        if (path.endsWith('/answer')) {
          return _json(200, {
            'data': {'ice_gathering_state': 'complete'},
          });
        }
        if (req.method == 'DELETE' && path.contains('/webrtc/session/')) {
          fixture.viewerCloseRequests++;
          await fixture.viewerCloseGate?.future;
          return _json(200, {'data': {}});
        }
        if (path.endsWith('/close')) {
          fixture.relayCloses++;
          return _json(200, {'data': {}});
        }
        if (path == '/api/cameras/$_cam1Id/timeline') {
          return _json(200, makeTimelineJson(empty: true));
        }
        return _json(404, {'error': 'not_found'});
      });

      final api = _makeApi(client);
      final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
      addTearDown(queue.dispose);

      await tester.pumpWidget(
        _host(
          CameraDetailScreen(
            pipController: CameraPipController(),
            isMeteredNetwork: () => false,
            camera: makeCamera(),
            api: api,
            snapshotQueue: queue,
            baseUri: _baseUri,
            bootstrap: _bootstrap(),
            liveRegistry: CameraLiveSessionRegistry(),
            peerFactory: fixture.peerFactory,
            now: _fixedNow,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      return fixture;
    }

    testWidgets(
      'AppLifecycleState.hidden keeps live stream active while paused stops it',
      (tester) async {
        _usePhoneViewport(tester);
        final fixture = await pumpLiveDetail(tester);
        final peer = fixture.peerFactory.created.single;
        peer.onConnectionState?.call('connected');
        peer.onFirstFrame?.call();
        await tester.pump();

        // Transient hidden state (e.g. Control Center / Face ID) keeps stream alive.
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        await tester.pump();
        expect(peer.disposed, isFalse);
        expect(fixture.viewerCloseRequests, 0);
        expect(fixture.relayCloses, 0);
        expect(find.text('Live'), findsOneWidget);

        // Actual background pause stops the stream cleanly.
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(peer.disposed, isTrue);
        expect(fixture.viewerCloseRequests, 1);
        expect(fixture.relayCloses, 1);

        await tester.pumpWidget(_host(const SizedBox.shrink()));
        await tester.pump();
      },
    );

    testWidgets(
      'a profile switch pending across pause does not reopen live until resume',
      (tester) async {
        _usePhoneViewport(tester);

        void background() {
          for (final state in const [
            AppLifecycleState.inactive,
            AppLifecycleState.hidden,
            AppLifecycleState.paused,
          ]) {
            tester.binding.handleAppLifecycleStateChanged(state);
          }
        }

        void foreground() {
          for (final state in const [
            AppLifecycleState.hidden,
            AppLifecycleState.inactive,
            AppLifecycleState.resumed,
          ]) {
            tester.binding.handleAppLifecycleStateChanged(state);
          }
        }

        Future<void> selectQuality(String optionKey) async {
          await tester.tap(
            find.byKey(const ValueKey<String>('camera_quality_button')),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(ValueKey<String>(optionKey)));
          await tester.pump();
        }

        final fixture = await pumpLiveDetail(tester);
        final peerFactory = fixture.peerFactory;
        expect(fixture.relayOpens, 1);
        expect(peerFactory.created, hasLength(1));
        final firstPeer = peerFactory.created.single;
        ShiftCircleButton audioButton() => tester.widget<ShiftCircleButton>(
          find.byKey(const ValueKey<String>('camera_audio_toggle_button')),
        );
        firstPeer.onAudioTrack?.call();
        await tester.pump();
        audioButton().onPressed!();
        await tester.pump();
        expect(audioButton().icon, Icons.volume_up_rounded);
        expect(firstPeer.audioMutedCalls.last, isFalse);

        var viewerCloseGate = fixture.viewerCloseGate = Completer<void>();
        await selectQuality('camera_quality_option_prof-$_cam1Id');
        expect(fixture.viewerCloseRequests, 1);
        expect(firstPeer.disposed, isTrue);
        expect(firstPeer.audioMutedCalls.last, isTrue);
        expect(audioButton().onPressed, isNull);
        expect(audioButton().icon, Icons.volume_off_rounded);

        background();
        await tester.pump();
        viewerCloseGate.complete();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(fixture.relayOpens, 1);
        expect(peerFactory.created, hasLength(1));

        foreground();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(fixture.relayOpens, 2);
        expect(peerFactory.created, hasLength(2));

        // Reverse ordering: pause and resume while a second switch's close is
        // still pending. The stale switch must not restart the resumed peer.
        viewerCloseGate = fixture.viewerCloseGate = Completer<void>();
        await selectQuality('camera_quality_option_auto');
        expect(fixture.viewerCloseRequests, 2);

        background();
        await tester.pump();
        foreground();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(fixture.relayOpens, 3);
        expect(peerFactory.created, hasLength(3));
        final resumedPeer = peerFactory.created.last;

        viewerCloseGate.complete();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(fixture.relayOpens, 3);
        expect(peerFactory.created, hasLength(3));
        expect(resumedPeer.disposed, isFalse);

        viewerCloseGate = fixture.viewerCloseGate = Completer<void>();
        await selectQuality('camera_quality_option_prof-$_cam1Id');
        expect(fixture.viewerCloseRequests, 3);
        await selectQuality('camera_quality_option_auto');
        await tester.pump(const Duration(milliseconds: 50));
        expect(fixture.relayOpens, 4);
        expect(peerFactory.created, hasLength(4));
        final replacementPeer = peerFactory.created.last;

        viewerCloseGate.complete();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(fixture.relayOpens, 4);
        expect(peerFactory.created, hasLength(4));
        expect(replacementPeer.disposed, isFalse);

        await tester.pumpWidget(_host(const SizedBox.shrink()));
        await tester.pump();
      },
    );

    testWidgets(
      'timeline prefers entry_id over id and never uses recording_block_id',
      (tester) async {
        _usePhoneViewport(tester);
        final thumbnailPaths = <String>[];
        final startUs = _fixedNow
            .subtract(const Duration(minutes: 20))
            .microsecondsSinceEpoch;
        final endUs = _fixedNow
            .subtract(const Duration(minutes: 10))
            .microsecondsSinceEpoch;

        final client = _FakeHttpClient((req) {
          final path = req.uri.path;
          if (path == '/api/cameras/$_cam1Id/snapshot') return _png(_fixedNow);
          if (path == '/api/cameras/$_cam1Id/timeline') {
            return _json(200, {
              'data': {
                'camera_source_id': _cam1Id,
                'from_us': _fixedNow
                    .subtract(const Duration(hours: 1))
                    .microsecondsSinceEpoch,
                'to_us': _fixedNow.microsecondsSinceEpoch,
                'blocks': [
                  {
                    'id': 'row-id-1',
                    'entry_id': 'entry-uuid-1',
                    'recording_block_id': 'wrong-rb-id-1',
                    'camera_source_id': _cam1Id,
                    'timeline_start_us': startUs,
                    'timeline_end_us': endUs,
                    'playable?': true,
                  },
                ],
                'gaps': [],
                'buckets': [],
              },
            });
          }
          if (path.startsWith(
            '/api/cameras/$_cam1Id/timeline/thumbnails/block/',
          )) {
            thumbnailPaths.add(path);
            return _png(_fixedNow);
          }
          return _json(404, {'error': 'not_found'});
        });

        final api = _makeApi(client);
        final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
        addTearDown(queue.dispose);

        await tester.pumpWidget(
          _host(
            CameraDetailScreen(
              pipController: CameraPipController(),
              isMeteredNetwork: () => false,
              camera: makeCamera(),
              api: api,
              snapshotQueue: queue,
              baseUri: _baseUri,
              bootstrap: _bootstrap(liveAvailable: false),
              now: _fixedNow,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(thumbnailPaths, [
          '/api/cameras/$_cam1Id/timeline/thumbnails/block/entry-uuid-1.jpg',
        ]);
      },
    );
  });

  group('CamerasScreen large-fleet scale, pinning & SWR', () {
    _FakeHttpClient makeLargeFleetClient({
      required List<String> queries,
      int offlineCount = 120,
      int onlineCount = 7880,
    }) {
      return _FakeHttpClient((req) {
        if (req.uri.path == '/api/query') {
          final body =
              jsonDecode(utf8.decode(req.body!)) as Map<String, Object?>;
          final q = body['query'] as String;
          queries.add(q);
          if (q.contains('by availability_status')) {
            return _json(200, {
              'results': [
                {'availability_status': 'available', 'cameras': onlineCount},
                {'availability_status': 'unavailable', 'cameras': offlineCount},
              ],
            });
          }
          if (q.contains('by region,availability_status')) {
            return _json(200, {
              'results': [
                {
                  'region': 'Region North',
                  'availability_status': 'available',
                  'cameras': 4000,
                },
                {
                  'region': 'Region East',
                  'availability_status': 'unavailable',
                  'cameras': offlineCount,
                },
                {
                  'region': 'Region East',
                  'availability_status': 'available',
                  'cameras': 3880,
                },
              ],
            });
          }
          if (q.contains('by vendor,availability_status')) {
            return _json(200, {
              'results': [
                {
                  'vendor': 'Acme Optics',
                  'availability_status': 'unavailable',
                  'cameras': offlineCount,
                },
                {
                  'vendor': 'Acme Optics',
                  'availability_status': 'available',
                  'cameras': onlineCount,
                },
              ],
            });
          }
          if (q.contains('by model,availability_status')) {
            return _json(200, {
              'results': [
                {
                  'model': 'Dome-X4',
                  'availability_status': 'available',
                  'cameras': onlineCount + offlineCount,
                },
              ],
            });
          }
          if (q.contains('last_event_type:"motion"')) {
            return _json(200, {
              'results': [
                {
                  ..._camJson(_cam2Id, 'West yard'),
                  'last_event_type': 'motion',
                  'last_event_at': _fixedNow
                      .subtract(const Duration(minutes: 5))
                      .toIso8601String(),
                },
              ],
            });
          }
          if (q.contains(' id:(')) {
            return _json(200, {
              'results': [_camJson(_cam1Id, 'North entrance')],
            });
          }
          if (q.contains('region:"Region East"')) {
            return _json(200, {
              'results': [
                _camJson(_cam3Id, 'East dock 1', status: 'unavailable'),
              ],
              'pagination': <String, Object?>{},
            });
          }
          return _json(200, {
            'results': [_camJson(_cam1Id, 'North entrance')],
            'pagination': <String, Object?>{},
          });
        }
        if (req.uri.path.endsWith('/snapshot')) {
          return _png(_fixedNow);
        }
        return _json(404, {'error': 'not_found'});
      });
    }

    testWidgets(
      'renders 8,000-camera headline, pinned strip, recent motion, worst-first groups, and drills into group grid',
      (tester) async {
        _usePhoneViewport(tester);
        final queries = <String>[];
        final client = makeLargeFleetClient(queries: queries);
        final api = _makeApi(client);
        final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
        addTearDown(queue.dispose);

        final starred = <String>{_cam1Id};

        await tester.pumpWidget(
          _host(
            CamerasScreen(
              api: api,
              snapshotQueue: queue,
              bootstrap: _bootstrap(),
              now: _fixedNow,
              initialStarredIds: Set.of(starred),
              onToggleStar: (id) async {
                if (!starred.remove(id)) starred.add(id);
                return Set.of(starred);
              },
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey<String>('cameras_headline')),
          findsOneWidget,
        );
        expect(find.text('120 offline'), findsOneWidget);
        expect(find.text('7,880 of 8,000 online'), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('cameras_quick_offline')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('cameras_quick_online')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('cameras_pinned_strip')),
          findsOneWidget,
        );
        expect(find.text('North entrance'), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('cameras_recent_motion_strip')),
          findsOneWidget,
        );
        expect(find.text('West yard'), findsOneWidget);
        expect(find.text('5m ago'), findsOneWidget);

        // Scroll down to the Groups section so Region rows are built.
        await tester.scrollUntilVisible(
          find.byKey(
            const ValueKey<String>('camera_group_row_region_Region North'),
          ),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();

        // Region East (with 120 offline) appears before Region North (0 offline).
        final eastPos = tester.getTopLeft(
          find.byKey(
            const ValueKey<String>('camera_group_row_region_Region East'),
          ),
        );
        final northPos = tester.getTopLeft(
          find.byKey(
            const ValueKey<String>('camera_group_row_region_Region North'),
          ),
        );
        expect(eastPos.dy, lessThan(northPos.dy));

        // Never lists all 8,000 cameras flat.
        expect(find.text('Load more'), findsNothing);

        // Switch to Vendor and Model dimensions.
        await tester.tap(
          find.byKey(const ValueKey<String>('cameras_group_by_vendor')),
        );
        await tester.pumpAndSettle();
        expect(find.text('Acme Optics · 120 offline'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey<String>('cameras_group_by_model')),
        );
        await tester.pumpAndSettle();
        expect(find.text('Dome-X4'), findsOneWidget);

        // Switch back to Region and drill into Region East grid.
        await tester.tap(
          find.byKey(const ValueKey<String>('cameras_group_by_region')),
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(
            const ValueKey<String>('camera_group_row_region_Region East'),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('East dock 1'), findsOneWidget);
        expect(queries.any((q) => q.contains('region:"Region East"')), isTrue);
      },
    );

    testWidgets(
      'SWR cache renders instantly when fresh (<60s) and refreshes silently when stale',
      (tester) async {
        _usePhoneViewport(tester);
        var currentNow = _fixedNow;
        final queries = <String>[];
        final client = makeLargeFleetClient(queries: queries);
        final api = CameraApi(
          api: ServiceRadarApi(httpClient: client, now: () => currentNow),
          httpClient: client,
          baseUri: _baseUri,
          auth: _FakeAuth(),
          now: () => currentNow,
        );
        final queue = CameraSnapshotQueue(api: api, now: () => currentNow);
        addTearDown(queue.dispose);

        // Populate SWR cache via first load.
        await api.loadCameraFleetSummary();
        final callsAfterSeed = queries.length;

        // Re-entry at +30s (fresh) skips refetch completely.
        currentNow = _fixedNow.add(const Duration(seconds: 30));
        await tester.pumpWidget(
          _host(
            CamerasScreen(
              api: api,
              snapshotQueue: queue,
              bootstrap: _bootstrap(),
              now: currentNow,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('120 offline'), findsOneWidget);
        expect(queries.length, callsAfterSeed);

        // Unmount and re-enter at +120s (stale): renders cached headline
        // immediately on frame 1 and triggers background refresh.
        await tester.pumpWidget(_host(const SizedBox.shrink()));
        currentNow = _fixedNow.add(const Duration(seconds: 120));
        await tester.pumpWidget(
          _host(
            CamerasScreen(
              api: api,
              snapshotQueue: queue,
              bootstrap: _bootstrap(),
              now: currentNow,
            ),
          ),
        );
        await tester.pump();
        expect(find.text('120 offline'), findsOneWidget);
        await tester.pumpAndSettle();
        expect(queries.length, greaterThan(callsAfterSeed));
      },
    );

    testWidgets(
      'hydrates instantly from disk cache on cold start and updates live via fleetListenable',
      (tester) async {
        _usePhoneViewport(tester);
        var currentNow = _fixedNow;
        final queries = <String>[];
        final refreshGate = Completer<void>();
        var offlineCount = 120;
        final baseClient = makeLargeFleetClient(
          queries: queries,
          offlineCount: 120,
        );
        final client = _FakeHttpClient((req) async {
          if (req.uri.path == '/api/query') {
            await refreshGate.future;
            final body =
                jsonDecode(utf8.decode(req.body!)) as Map<String, Object?>;
            final q = body['query'] as String;
            queries.add(q);
            if (q.contains('by availability_status')) {
              return _json(200, {
                'results': [
                  {
                    'availability_status': 'available',
                    'cameras': 8000 - offlineCount,
                  },
                  {
                    'availability_status': 'unavailable',
                    'cameras': offlineCount,
                  },
                ],
              });
            }
            if (q.contains('by region,availability_status')) {
              return _json(200, {
                'results': [
                  {
                    'region': 'Region East',
                    'availability_status': 'unavailable',
                    'cameras': offlineCount,
                  },
                  {
                    'region': 'Region East',
                    'availability_status': 'available',
                    'cameras': 4000 - offlineCount,
                  },
                ],
              });
            }
            return _json(200, {'results': <Object>[]});
          }
          return baseClient.send(req);
        });

        final seededAt = _fixedNow.subtract(const Duration(seconds: 90));
        final seededSnapshot = CameraFleetSnapshot(
          totalCount: 8000,
          onlineCount: 7880,
          offlineCount: 120,
          unknownCount: 0,
          asOf: seededAt,
          groups: const {
            CameraGroupBy.region: [
              CameraGroupSummary(
                id: 'Region East',
                rawKey: 'Region East',
                label: 'Region East',
                groupBy: CameraGroupBy.region,
                totalCount: 4000,
                offlineCount: 120,
                onlineCount: 3880,
                unknownCount: 0,
                fraction: 1.0,
              ),
            ],
          },
        );

        final api = CameraApi(
          api: ServiceRadarApi(httpClient: client, now: () => currentNow),
          httpClient: client,
          baseUri: _baseUri,
          auth: _FakeAuth(),
          now: () => currentNow,
          loadDiskCache: () async =>
              (snapshot: seededSnapshot.toCacheJson(), cachedAt: seededAt),
        );
        final queue = CameraSnapshotQueue(api: api, now: () => currentNow);
        addTearDown(queue.dispose);

        await tester.pumpWidget(
          _host(
            CamerasScreen(
              api: api,
              snapshotQueue: queue,
              bootstrap: _bootstrap(),
              now: currentNow,
            ),
          ),
        );
        // Disk hydration resolves without waiting on the blocked network.
        await tester.pump();
        await tester.pump();

        expect(find.text('120 offline'), findsOneWidget);
        expect(find.text('7,880 of 8,000 online'), findsOneWidget);

        // Background refresh finishes with updated counts and updates via
        // fleetListenable smoothly.
        offlineCount = 42;
        refreshGate.complete();
        await tester.pumpAndSettle();

        expect(find.text('42 offline'), findsOneWidget);
        expect(find.text('7,958 of 8,000 online'), findsOneWidget);
      },
    );
  });

  group('Camera query replacement and PTZ capability gating', () {
    Finder searchField() => find.descendant(
      of: find.byKey(const ValueKey<String>('cameras_search_field')),
      matching: find.byType(EditableText),
    );

    Future<void> search(WidgetTester tester, String text) async {
      await tester.enterText(searchField(), text);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      await tester.pump();
    }

    testWidgets(
      'replacing a search during Load more re-enables pagination and a failed replacement shows its error',
      (tester) async {
        _usePhoneViewport(tester);
        final heldLoadMore = Completer<MobileHttpResponse>();
        addTearDown(() {
          if (!heldLoadMore.isCompleted) {
            heldLoadMore.complete(_json(200, {'results': <Object?>[]}));
          }
        });
        final pageRequests = <Map<String, Object?>>[];
        final client = _FakeHttpClient((req) {
          if (req.uri.path != '/api/query') {
            return _json(404, {'error': 'not_found'});
          }
          final body =
              jsonDecode(utf8.decode(req.body!)) as Map<String, Object?>;
          final q = body['query'] as String;
          final cursor = body['cursor'];
          if (q.contains('%alpha%')) {
            pageRequests.add(body);
            if (cursor != null) return heldLoadMore.future;
            return _json(200, {
              'results': [_camJson(_cam1Id, 'Alpha one')],
              'pagination': {'next_cursor': 'alpha-2'},
            });
          }
          if (q.contains('%beta%')) {
            pageRequests.add(body);
            if (cursor != null) {
              return _json(200, {
                'results': [_camJson(_cam3Id, 'Beta two')],
                'pagination': <String, Object?>{},
              });
            }
            return _json(200, {
              'results': [_camJson(_cam2Id, 'Beta one')],
              'pagination': {'next_cursor': 'beta-2'},
            });
          }
          if (q.contains('%gamma%')) {
            return _json(400, {'error': 'invalid_query'});
          }
          return _json(200, {
            'results': [
              _camJson(_cam1Id, 'Alpha one'),
              _camJson(_cam2Id, 'Beta one'),
            ],
            'pagination': <String, Object?>{},
          });
        });
        final api = _makeApi(client);
        final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
        addTearDown(queue.dispose);

        await tester.pumpWidget(
          _host(
            CamerasScreen(
              api: api,
              snapshotQueue: queue,
              bootstrap: _bootstrap(),
              now: _fixedNow,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await search(tester, 'alpha');
        expect(find.text('Alpha one'), findsOneWidget);
        final loadMore = find.widgetWithText(OutlinedButton, 'Load more');
        await tester.ensureVisible(loadMore);
        await tester.tap(loadMore);
        await tester.pump();
        expect(pageRequests.last['cursor'], 'alpha-2');

        await search(tester, 'beta');
        await tester.pumpAndSettle();
        expect(find.text('Beta one'), findsOneWidget);
        final betaLoadMore = find.widgetWithText(OutlinedButton, 'Load more');
        await tester.ensureVisible(betaLoadMore);
        expect(
          tester.widget<OutlinedButton>(betaLoadMore).onPressed,
          isNotNull,
        );
        await tester.tap(betaLoadMore);
        await tester.pumpAndSettle();
        expect(pageRequests.last['query'], contains('%beta%'));
        expect(pageRequests.last['cursor'], 'beta-2');
        expect(find.text('Beta two'), findsOneWidget);

        await search(tester, 'gamma');
        await tester.pumpAndSettle();
        expect(find.text('Could not load cameras'), findsOneWidget);
        expect(find.text('Beta one'), findsNothing);
        expect(find.text('Beta two'), findsNothing);
      },
    );

    CameraPtzController ptzController(CameraPtzCapabilities caps) =>
        CameraPtzController(
          api: _makeApi(
            _FakeHttpClient((_) => _json(404, {'error': 'not_found'})),
          ),
          cameraSourceId: _cam1Id,
          initialCapabilities: caps,
        );

    testWidgets('a zoom-only camera shows zoom controls but no D-pad', (
      tester,
    ) async {
      final controller = ptzController(const CameraPtzCapabilities(zoom: true));
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        _host(Scaffold(body: CameraPtzPanel(controller: controller))),
      );
      await tester.pump();

      expect(find.byKey(const ValueKey('camera_ptz_zoom_in')), findsOneWidget);
      expect(find.byKey(const ValueKey('camera_ptz_zoom_out')), findsOneWidget);
      expect(find.byKey(const ValueKey('camera_ptz_up')), findsNothing);
      expect(find.byKey(const ValueKey('camera_ptz_left')), findsNothing);
    });

    testWidgets('a pan/tilt-only camera shows the D-pad but no zoom', (
      tester,
    ) async {
      final controller = ptzController(
        const CameraPtzCapabilities(panTilt: true),
      );
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        _host(Scaffold(body: CameraPtzPanel(controller: controller))),
      );
      await tester.pump();

      expect(find.byKey(const ValueKey('camera_ptz_up')), findsOneWidget);
      expect(find.byKey(const ValueKey('camera_ptz_zoom_in')), findsNothing);
    });

    Widget fullscreen(Map<String, Object?> caps, CameraPtzController c) {
      final camera = CameraSource.fromJson({
        ..._camJson(_cam1Id, 'North entrance'),
        'ptz_capabilities': caps,
      });
      return _host(
        CameraFullscreenPage(
          key: ValueKey<Object>(c),
          camera: camera,
          listenable: ChangeNotifier(),
          ptzController: c,
          buildVideoStage: (_) => const ColoredBox(color: Colors.black),
          isRecordingMode: () => false,
          statusBadgeLabel: () => 'Live',
          isLiveActive: () => true,
          qualityLabel: () => 'Auto',
          selectedProfileId: () => null,
          onSelectProfile: (_) {},
          isPlayingRecording: () => false,
          onPreviousBlock: () {},
          onBack10: () {},
          onTogglePlay: () {},
          onForward10: () {},
          onNextBlock: () {},
          onBackToLive: () {},
          initialPtzVisible: true,
        ),
      );
    }

    testWidgets(
      'fullscreen offers no movement overlay for a preset-only camera',
      (tester) async {
        final presetOnly = ptzController(
          const CameraPtzCapabilities(presets: true),
        );
        addTearDown(presetOnly.dispose);
        await tester.pumpWidget(fullscreen({'presets': true}, presetOnly));
        await tester.pump();

        expect(
          find.byKey(const ValueKey<String>('camera_fullscreen_ptz_toggle')),
          findsNothing,
        );
        expect(find.byType(CameraPtzOverlayPad), findsNothing);

        final zoomCapable = ptzController(
          const CameraPtzCapabilities(zoom: true, presets: true),
        );
        addTearDown(zoomCapable.dispose);
        await tester.pumpWidget(
          fullscreen({'zoom': true, 'presets': true}, zoomCapable),
        );
        await tester.pump();

        expect(
          find.byKey(const ValueKey<String>('camera_fullscreen_ptz_toggle')),
          findsOneWidget,
        );
        expect(find.byType(CameraPtzOverlayPad), findsOneWidget);
      },
    );
  });

  group('Detections, overlays, and semantic video search', () {
    testWidgets(
      'CameraDetailScreen shows detection clip filters and markers, plays clip with overlay, and toggles boxes',
      (tester) async {
        _usePhoneViewport(tester);
        final blockStart = _fixedNow.subtract(const Duration(minutes: 15));
        final blockEnd = _fixedNow.subtract(const Duration(minutes: 5));
        final clipStart = blockStart.add(const Duration(minutes: 2));
        final clipPeak = clipStart.add(const Duration(seconds: 5));
        final clipEnd = clipStart.add(const Duration(seconds: 12));

        final peerFactory = _FakeWebRtcPeerFactory();
        final hlsFactory = _FakeHlsPlayerFactory();
        final client = _FakeHttpClient((req) {
          final path = req.uri.path;
          if (path == '/api/cameras/$_cam1Id/snapshot' ||
              path.startsWith('/api/cameras/$_cam1Id/timeline/thumbnails/')) {
            return _png(_fixedNow);
          }
          if (path == '/api/camera-relay-sessions' && req.method == 'POST') {
            return _json(200, {
              'data': {
                'id': _relay1Id,
                'camera_source_id': _cam1Id,
                'status': 'active',
                'playback_state': 'ready',
                'webrtc_enabled': true,
                'ice_servers': [],
              },
            });
          }
          if (path == '/api/camera-relay-sessions/$_relay1Id/webrtc/session' &&
              req.method == 'POST') {
            return _json(200, {
              'data': {
                'relay_session_id': _relay1Id,
                'viewer_session_id': _viewer1Id,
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
                'relay_session_id': _relay1Id,
                'viewer_session_id': _viewer1Id,
                'remote_ice_candidates': [],
                'ice_gathering_state': 'complete',
              },
            });
          }
          if (path == '/api/cameras/$_cam1Id/timeline') {
            return _json(200, {
              'data': {
                'camera_source_id': _cam1Id,
                'from_us': _fixedNow
                    .subtract(const Duration(hours: 1))
                    .microsecondsSinceEpoch,
                'to_us': _fixedNow.microsecondsSinceEpoch,
                'blocks': [
                  {
                    'id': 'blk-det-1',
                    'entry_id': 'entry-det-1',
                    'camera_source_id': _cam1Id,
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
          if (path == '/api/cameras/$_cam1Id/timeline/clips') {
            return _json(200, {
              'data': {
                'camera_source_id': _cam1Id,
                'from_us': _fixedNow
                    .subtract(const Duration(hours: 1))
                    .microsecondsSinceEpoch,
                'to_us': _fixedNow.microsecondsSinceEpoch,
                'counts': {
                  'smart': 1,
                  'basic': 0,
                  'all': 1,
                  'person': 1,
                  'vehicle': 0,
                },
                'markers': [
                  {
                    'id': 'm-person-1',
                    'category': 'person',
                    'smart_type': 'smart',
                    'label': 'Person',
                    'confidence': 0.94,
                    'start_us': clipStart.microsecondsSinceEpoch,
                    'end_us': clipEnd.microsecondsSinceEpoch,
                    'peak_ts_us': clipPeak.microsecondsSinceEpoch,
                  },
                ],
                'clips': [
                  {
                    'id': 'clip-person-1',
                    'category': 'person',
                    'smart_type': 'smart',
                    'source_kind': 'visual_ai',
                    'label': 'Person',
                    'confidence': 0.94,
                    'start_us': clipStart.microsecondsSinceEpoch,
                    'end_us': clipEnd.microsecondsSinceEpoch,
                    'peak_ts_us': clipPeak.microsecondsSinceEpoch,
                    'catalog_entry_id': 'entry-det-1',
                    'visual_frame_id': 'vf-1',
                    'bbox': [0.1, 0.2, 0.4, 0.8],
                    'caption_text': 'Person walking near gate',
                  },
                ],
                'page': 1,
                'per_page': 24,
                'total_count': 1,
                'total_pages': 1,
              },
            });
          }
          if (path == '/api/cameras/$_cam1Id/timeline/overlays') {
            return _json(200, {
              'data': {
                'vantage_available': true,
                'detections': [
                  {
                    'visual_frame_id': 'vf-1',
                    'timeline_ts_us': clipPeak.microsecondsSinceEpoch,
                    'start_us': clipStart.microsecondsSinceEpoch,
                    'end_us': clipEnd.microsecondsSinceEpoch,
                    'bbox': [0.1, 0.2, 0.4, 0.8],
                    'object_class': 'person',
                    'score': 0.94,
                  },
                ],
              },
            });
          }
          if (path == '/api/mobile/v1/cameras/$_cam1Id/playback') {
            final body =
                jsonDecode(utf8.decode(req.body!)) as Map<String, Object?>;
            final fromUs = body['from_us']! as int;
            return _json(200, {
              'data': {
                'playlist_path':
                    '/api/mobile/v1/hls/synthetic-det-ticket/index.m3u8',
                'expires_at': _fixedNow
                    .add(const Duration(minutes: 10))
                    .toIso8601String(),
                'from_us': fromUs,
                'to_us': body['to_us'],
              },
            });
          }
          return _json(200, {'ok': true});
        });

        final api = _makeApi(client);
        final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
        addTearDown(queue.dispose);
        final pipController = CameraPipController();
        addTearDown(pipController.dispose);

        await tester.pumpWidget(
          _host(
            CameraDetailScreen(
              pipController: pipController,
              camera: CameraSource.fromJson(
                _camJson(_cam1Id, 'North entrance', site: 'North campus'),
              ),
              api: api,
              snapshotQueue: queue,
              baseUri: _baseUri,
              bootstrap: _bootstrap(),
              liveRegistry: CameraLiveSessionRegistry(),
              peerFactory: peerFactory,
              hlsPlayerFactory: hlsFactory,
              isMeteredNetwork: () => false,
              now: _fixedNow,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));

        expect(
          find.byKey(const ValueKey<String>('camera_clips_mode_smart')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('camera_clips_mode_basic')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('camera_clips_mode_all')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('camera_clips_category_person')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('camera_clips_category_vehicle')),
          findsOneWidget,
        );
        expect(
          find.byKey(
            const ValueKey<String>('camera_recordings_tab_detections'),
          ),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('camera_recordings_tab_timeline')),
          findsOneWidget,
        );
        // Raw recording blocks are NOT shown below Detections tab.
        expect(find.text('Recorded, 10 min'), findsNothing);
        expect(find.text('Detections & Clips'), findsOneWidget);
        expect(find.text('Person walking near gate'), findsOneWidget);

        // Tap the detection clip card to start recorded playback with overlay + scrubber.
        final clipCard = find.byKey(
          const ValueKey<String>('camera_event_clip_clip-person-1'),
        );
        await tester.ensureVisible(clipCard);
        await tester.tap(clipCard);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        // Position player within clip window so overlay matches.
        hlsFactory.created.first.currentPosition = const Duration(seconds: 5);
        hlsFactory.created.first.onStateChanged?.call();
        await tester.pump();

        expect(find.byKey(const ValueKey('fake_hls_video')), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('camera_playback_scrubber')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('camera_detection_overlay')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('camera_overlay_toggle_button')),
          findsOneWidget,
        );

        // Toggle boxes off, then back on.
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_overlay_toggle_button')),
        );
        await tester.pump();
        expect(
          find.byKey(const ValueKey<String>('camera_detection_overlay')),
          findsNothing,
        );

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_overlay_toggle_button')),
        );
        await tester.pump();
        expect(
          find.byKey(const ValueKey<String>('camera_detection_overlay')),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'CameraDetailScreen per-camera semantic search plays hit with overlay and handles 503 calmly',
      (tester) async {
        _usePhoneViewport(tester);
        final hitStart = _fixedNow.subtract(const Duration(minutes: 10));
        final hitPeak = hitStart.add(const Duration(seconds: 4));
        final hitEnd = hitStart.add(const Duration(seconds: 12));
        final searchRequests = <Uri>[];
        var returnUnavailable = false;
        final hlsFactory = _FakeHlsPlayerFactory();

        final client = _FakeHttpClient((req) {
          final path = req.uri.path;
          if (path == '/api/cameras/$_cam1Id/snapshot' ||
              path.startsWith('/api/cameras/$_cam1Id/timeline/thumbnails/')) {
            return _png(_fixedNow);
          }
          if (path == '/api/camera-relay-sessions' && req.method == 'POST') {
            return _json(200, {
              'data': {
                'id': _relay1Id,
                'camera_source_id': _cam1Id,
                'status': 'active',
                'playback_state': 'ready',
                'webrtc_enabled': true,
                'ice_servers': [],
              },
            });
          }
          if (path == '/api/camera-relay-sessions/$_relay1Id/webrtc/session' &&
              req.method == 'POST') {
            return _json(200, {
              'data': {
                'relay_session_id': _relay1Id,
                'viewer_session_id': _viewer1Id,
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
                'relay_session_id': _relay1Id,
                'viewer_session_id': _viewer1Id,
                'remote_ice_candidates': [],
                'ice_gathering_state': 'complete',
              },
            });
          }
          if (path == '/api/cameras/$_cam1Id/timeline') {
            return _json(200, {
              'data': {
                'camera_source_id': _cam1Id,
                'from_us': _fixedNow
                    .subtract(const Duration(hours: 1))
                    .microsecondsSinceEpoch,
                'to_us': _fixedNow.microsecondsSinceEpoch,
                'blocks': [
                  {
                    'id': 'blk-srch-1',
                    'entry_id': 'entry-srch-1',
                    'camera_source_id': _cam1Id,
                    'timeline_start_us': hitStart
                        .subtract(const Duration(minutes: 2))
                        .microsecondsSinceEpoch,
                    'timeline_end_us': hitEnd
                        .add(const Duration(minutes: 2))
                        .microsecondsSinceEpoch,
                    'playable?': true,
                  },
                ],
                'gaps': [],
                'buckets': [],
              },
            });
          }
          if (path == '/api/cameras/$_cam1Id/timeline/clips') {
            return _json(404, {'error': 'route_not_found'});
          }
          if (path == '/api/cameras/search') {
            searchRequests.add(req.uri);
            if (returnUnavailable) {
              return _json(503, {'error': 'search_embedder_unavailable'});
            }
            return _json(200, {
              'data': {
                'query': 'person in red jacket',
                'results': [
                  {
                    'camera_source_id': _cam1Id,
                    'camera_display_name': 'North entrance',
                    'catalog_entry_id': 'entry-srch-1',
                    'visual_frame_id': 'vf-srch-1',
                    'clip_start_us': hitStart.microsecondsSinceEpoch,
                    'clip_end_us': hitEnd.microsecondsSinceEpoch,
                    'best_timeline_ts_us': hitPeak.microsecondsSinceEpoch,
                    'score': 0.92,
                    'object_class': 'person',
                    'caption_text': 'Red jacket crossing entry',
                    'dominant_colors': ['red'],
                    'bbox': [0.2, 0.15, 0.55, 0.85],
                    'frame_detections': [
                      {
                        'visual_frame_id': 'vf-srch-1',
                        'timeline_ts_us': hitPeak.microsecondsSinceEpoch,
                        'start_us': hitStart.microsecondsSinceEpoch,
                        'end_us': hitEnd.microsecondsSinceEpoch,
                        'bbox': [0.2, 0.15, 0.55, 0.85],
                        'object_class': 'person',
                        'score': 0.92,
                      },
                    ],
                  },
                ],
              },
            });
          }
          if (path == '/api/cameras/$_cam1Id/timeline/overlays') {
            return _json(200, {
              'data': {
                'vantage_available': true,
                'detections': [
                  {
                    'visual_frame_id': 'vf-srch-1',
                    'timeline_ts_us': hitPeak.microsecondsSinceEpoch,
                    'start_us': hitStart.microsecondsSinceEpoch,
                    'end_us': hitEnd.microsecondsSinceEpoch,
                    'bbox': [0.2, 0.15, 0.55, 0.85],
                    'object_class': 'person',
                    'score': 0.92,
                  },
                ],
              },
            });
          }
          if (path == '/api/mobile/v1/cameras/$_cam1Id/playback') {
            final body =
                jsonDecode(utf8.decode(req.body!)) as Map<String, Object?>;
            final fromUs = body['from_us']! as int;
            return _json(200, {
              'data': {
                'playlist_path':
                    '/api/mobile/v1/hls/synthetic-srch-ticket/index.m3u8',
                'expires_at': _fixedNow
                    .add(const Duration(minutes: 10))
                    .toIso8601String(),
                'from_us': fromUs,
                'to_us': body['to_us'],
              },
            });
          }
          return _json(200, {'ok': true});
        });

        final api = _makeApi(client);
        final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
        addTearDown(queue.dispose);
        final pipController = CameraPipController();
        addTearDown(pipController.dispose);

        await tester.pumpWidget(
          _host(
            CameraDetailScreen(
              pipController: pipController,
              camera: CameraSource.fromJson(
                _camJson(_cam1Id, 'North entrance', site: 'North campus'),
              ),
              api: api,
              snapshotQueue: queue,
              baseUri: _baseUri,
              bootstrap: _bootstrap(),
              liveRegistry: CameraLiveSessionRegistry(),
              peerFactory: _FakeWebRtcPeerFactory(),
              hlsPlayerFactory: hlsFactory,
              isMeteredNetwork: () => false,
              now: _fixedNow,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));

        await tester.enterText(
          find.byKey(const ValueKey<String>('camera_timeline_search_input')),
          'person in red jacket',
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_timeline_search_submit')),
        );
        await tester.pumpAndSettle();

        expect(searchRequests, hasLength(1));
        expect(
          searchRequests.first.queryParameters['q'],
          'person in red jacket',
        );
        expect(
          searchRequests.first.queryParameters['camera_source_id'],
          _cam1Id,
        );
        expect(find.text('92%'), findsOneWidget);
        expect(find.text('Red jacket crossing entry'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_timeline_search_hit_0')),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        hlsFactory.created.first.currentPosition = const Duration(seconds: 6);
        hlsFactory.created.first.onStateChanged?.call();
        await tester.pump();

        expect(find.byKey(const ValueKey('fake_hls_video')), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('camera_detection_overlay')),
          findsOneWidget,
        );

        // 503 unavailable displays calm notice without disrupting playback.
        returnUnavailable = true;
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_timeline_search_submit')),
        );
        await tester.pumpAndSettle();
        expect(find.text('Visual search workers unavailable'), findsOneWidget);
        expect(find.byKey(const ValueKey('fake_hls_video')), findsOneWidget);
      },
    );

    testWidgets(
      'CamerasScreen fleet semantic search filters by subject and range and opens hit',
      (tester) async {
        _usePhoneViewport(tester);
        final searchRequests = <Uri>[];
        final hitTs = _fixedNow.subtract(const Duration(hours: 2));
        final client = _FakeHttpClient((req) {
          if (req.uri.path == '/api/query') {
            return _json(200, {
              'results': [_camJson(_cam1Id, 'North entrance')],
              'pagination': <String, Object?>{},
            });
          }
          if (req.uri.path == '/api/cameras/$_cam1Id/snapshot' ||
              req.uri.path.contains('/timeline/thumbnails/')) {
            return _png(_fixedNow);
          }
          if (req.uri.path == '/api/cameras/search') {
            searchRequests.add(req.uri);
            return _json(200, {
              'data': {
                'query': 'white van',
                'results': [
                  {
                    'camera_source_id': _cam2Id,
                    'camera_display_name': 'South gate',
                    'catalog_entry_id': 'entry-fleet-1',
                    'clip_start_us': hitTs.microsecondsSinceEpoch,
                    'clip_end_us': hitTs
                        .add(const Duration(seconds: 8))
                        .microsecondsSinceEpoch,
                    'best_timeline_ts_us': hitTs
                        .add(const Duration(seconds: 3))
                        .microsecondsSinceEpoch,
                    'score': 0.93,
                    'object_class': 'vehicle',
                    'caption_text': 'White cargo van near gate',
                  },
                  {
                    'camera_source_id': _cam3Id,
                    'camera_display_name': 'Old lot',
                    'catalog_entry_id': 'entry-fleet-2',
                    'clip_start_us': hitTs.microsecondsSinceEpoch,
                    'clip_end_us': hitTs
                        .add(const Duration(seconds: 6))
                        .microsecondsSinceEpoch,
                    'best_timeline_ts_us': hitTs
                        .add(const Duration(seconds: 2))
                        .microsecondsSinceEpoch,
                    'score': 0.81,
                    'object_class': 'vehicle',
                    'camera_retired_at': _fixedNow
                        .subtract(const Duration(days: 1))
                        .toIso8601String(),
                  },
                ],
              },
            });
          }
          return _json(404, {'error': 'not_found'});
        });
        final api = _makeApi(client);
        final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
        addTearDown(queue.dispose);

        CameraSemanticSearchHit? openedHit;
        await tester.pumpWidget(
          _host(
            CamerasScreen(
              api: api,
              snapshotQueue: queue,
              bootstrap: _bootstrap(),
              now: _fixedNow,
              onOpenSearchHit: (hit) => openedHit = hit,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(
          find.byKey(const ValueKey<String>('cameras_mode_video_search')),
        );
        await tester.pumpAndSettle();

        await tester.enterText(
          find.byKey(const ValueKey<String>('cameras_fleet_semantic_input')),
          'white van',
        );
        final vehicleChip = find.byKey(
          const ValueKey<String>('cameras_semantic_subject_vehicle'),
        );
        await tester.ensureVisible(vehicleChip);
        await tester.tap(vehicleChip);
        final rangeChip = find.byKey(
          const ValueKey<String>('cameras_semantic_range_7d'),
        );
        await tester.ensureVisible(rangeChip);
        await tester.tap(rangeChip);
        await tester.tap(
          find.byKey(const ValueKey<String>('cameras_fleet_semantic_submit')),
        );
        await tester.pumpAndSettle();

        expect(searchRequests, hasLength(1));
        final params = searchRequests.first.queryParameters;
        expect(params['q'], 'white van');
        expect(params['object_class'], 'vehicle');
        expect(params['limit'], '20');
        final fromUs = int.parse(params['from_us']!);
        final toUs = int.parse(params['to_us']!);
        expect(toUs - fromUs, const Duration(days: 7).inMicroseconds);

        expect(find.text('2 matching clips'), findsOneWidget);
        expect(find.text('South gate'), findsOneWidget);
        expect(find.text('93%'), findsOneWidget);
        expect(find.text('White cargo van near gate'), findsOneWidget);
        expect(find.text('Old lot'), findsOneWidget);
        expect(find.text('Removed'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey<String>('cameras_fleet_semantic_hit_0')),
        );
        await tester.pump();
        expect(openedHit?.cameraSourceId, _cam2Id);
        expect(openedHit?.scorePercent, 93);
      },
    );

    testWidgets(
      'CameraPlaybackScrubber renders smart markers and seeks on tap and quick-jump chip',
      (tester) async {
        _usePhoneViewport(tester);
        final winStart = _fixedNow.subtract(const Duration(minutes: 10));
        final winStartUs = winStart.microsecondsSinceEpoch;
        final winEndUs = _fixedNow.microsecondsSinceEpoch;
        final smartPeakUs =
            winStartUs + const Duration(minutes: 2).inMicroseconds;
        final sought = <Duration>[];
        CameraEventMarker? tappedMarker;

        final window = CameraPlaybackWindow(
          playlistPath: '/api/mobile/v1/hls/synthetic-scrub/index.m3u8',
          expiresAt: _fixedNow.add(const Duration(minutes: 10)),
          fromUs: winStartUs,
          toUs: winEndUs,
        );
        final smartMarker = CameraEventMarker(
          id: 'sm-1',
          category: CameraDetectionCategory.person,
          smartType: 'smart',
          label: 'Person',
          confidence: 0.92,
          startUs: smartPeakUs - 2000000,
          endUs: smartPeakUs + 3000000,
          peakTsUs: smartPeakUs,
        );
        final motionMarker = CameraEventMarker(
          id: 'mo-1',
          category: CameraDetectionCategory.motion,
          smartType: 'basic',
          label: 'Motion',
          startUs: winStartUs + 30000000,
          endUs: winStartUs + 45000000,
          peakTsUs: winStartUs + 35000000,
        );

        await tester.pumpWidget(
          _host(
            Scaffold(
              body: Padding(
                padding: const EdgeInsets.only(top: 60),
                child: CameraPlaybackScrubber(
                  window: window,
                  position: const Duration(minutes: 1),
                  duration: const Duration(minutes: 10),
                  markers: [motionMarker, smartMarker],
                  onSeek: sought.add,
                  onTapMarker: (m) => tappedMarker = m,
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        // Tap track midpoint -> seeks to ~5 min.
        final track = find.byKey(
          const ValueKey<String>('camera_playback_scrubber_track'),
        );
        await tester.tap(track);
        await tester.pump();
        expect(sought, hasLength(1));
        expect(
          sought.last.inSeconds,
          closeTo(const Duration(minutes: 5).inSeconds, 2),
        );

        // Quick-jump chip seeks to peak - 2s pre-roll.
        final chip = find.byKey(
          const ValueKey<String>('camera_scrubber_chip_sm-1'),
        );
        expect(chip, findsOneWidget);
        expect(find.textContaining('Person 92%'), findsOneWidget);
        await tester.tap(chip);
        await tester.pump();
        expect(sought.last, const Duration(minutes: 1, seconds: 58));
        expect(tappedMarker?.id, 'sm-1');
      },
    );

    testWidgets(
      'CameraRecordingsTimeline handles Smart empty state, Sources sheet, Timeline quick strip, and unsupported server banner',
      (tester) async {
        _usePhoneViewport(tester);
        final blockStart = _fixedNow.subtract(const Duration(minutes: 20));
        final blockEnd = _fixedNow.subtract(const Duration(minutes: 5));
        final client = _FakeHttpClient((req) => _png(_fixedNow));
        final api = _makeApi(client);
        final queue = CameraSnapshotQueue(api: api, now: () => _fixedNow);
        addTearDown(queue.dispose);

        CameraDetectionMode? selectedMode;
        String? toggledSource;
        String? toggledLabel;
        int? selectedSeverity;
        var resetCalled = false;
        CameraEventClip? selectedClip;

        final coverage = CameraTimelineCoverage(
          cameraSourceId: _cam1Id,
          fromUs: _fixedNow
              .subtract(const Duration(hours: 1))
              .microsecondsSinceEpoch,
          toUs: _fixedNow.microsecondsSinceEpoch,
          blocks: [
            CameraTimelineBlock(
              id: 'blk-t1',
              cameraSourceId: _cam1Id,
              timelineStartUs: blockStart.microsecondsSinceEpoch,
              timelineEndUs: blockEnd.microsecondsSinceEpoch,
              playable: true,
            ),
          ],
          gaps: const [],
          buckets: const [],
        );

        // 1. Smart mode empty state offers 1-tap switch to All + Sources sheet works.
        final emptySmartState = CameraRecordingsState(
          selectedDay: DateTime(_fixedNow.year, _fixedNow.month, _fixedNow.day),
          coverage: coverage,
          clipsSupported: true,
          clipsMode: CameraDetectionMode.smart,
          clipsPage: CameraEventClipsPage(
            cameraSourceId: _cam1Id,
            fromUs: coverage.fromUs,
            toUs: coverage.toUs,
            counts: const {'smart': 0, 'basic': 2, 'all': 2},
            sourceCounts: const {'visual_ai': 0, 'mqtt': 2},
            labelCounts: const [
              CameraLabelFacet(
                labelKey: 'tree_sway',
                label: 'Tree sway',
                count: 2,
              ),
            ],
          ),
        );

        await tester.pumpWidget(
          _host(
            Scaffold(
              body: CameraRecordingsTimeline(
                cameraId: _cam1Id,
                state: emptySmartState,
                snapshotQueue: queue,
                now: _fixedNow,
                onSelectDay: (_) {},
                onSelectBlock: (_) {},
                onJumpToNextAfter: (_) {},
                onRetry: () {},
                onSelectMode: (m) => selectedMode = m,
                onToggleMutedSource: (s) => toggledSource = s,
                onToggleMutedLabel: (l) => toggledLabel = l,
                onChangeMinSeverity: (v) => selectedSeverity = v,
                onResetVisibilityFilters: () => resetCalled = true,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.text('No smart object detections for this day'),
          findsOneWidget,
        );
        // Basic category chips are hidden while in Smart mode.
        expect(
          find.byKey(const ValueKey<String>('camera_clips_category_motion')),
          findsNothing,
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_clips_show_all_button')),
        );
        await tester.pump();
        expect(selectedMode, CameraDetectionMode.all);

        // Open Sources & Noise Control sheet and toggle source, label, severity, reset.
        final sourcesButton = find.byKey(
          const ValueKey<String>('camera_clips_sources_button'),
        );
        await tester.ensureVisible(sourcesButton);
        await tester.tap(sourcesButton);
        await tester.pumpAndSettle();
        expect(find.text('Sources & Noise Control'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_source_toggle_mqtt')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_label_toggle_tree_sway')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_severity_option_3')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_sources_reset_button')),
        );
        await tester.pump();
        expect(toggledSource, 'mqtt');
        expect(toggledLabel, 'tree_sway');
        expect(selectedSeverity, 3);
        expect(resetCalled, isTrue);

        // Dismiss sheet.
        Navigator.of(tester.element(find.text('Sources & Noise Control')))
            .pop();
        await tester.pumpAndSettle();

        // 2. Timeline tab shows Smart Detections strip and sorts smart badges before basic.
        final smartClip = CameraEventClip(
          id: 'sc-1',
          category: CameraDetectionCategory.package,
          smartType: 'smart',
          label: 'Package',
          confidence: 0.88,
          startUs: blockStart
              .add(const Duration(minutes: 2))
              .microsecondsSinceEpoch,
          endUs: blockStart
              .add(const Duration(minutes: 3))
              .microsecondsSinceEpoch,
          peakTsUs: blockStart
              .add(const Duration(minutes: 2, seconds: 10))
              .microsecondsSinceEpoch,
        );
        final smartTimelineState = CameraRecordingsState(
          selectedDay: DateTime(_fixedNow.year, _fixedNow.month, _fixedNow.day),
          coverage: coverage,
          clipsSupported: true,
          clipsMode: CameraDetectionMode.smart,
          clipsPage: CameraEventClipsPage(
            cameraSourceId: _cam1Id,
            fromUs: coverage.fromUs,
            toUs: coverage.toUs,
            clips: [smartClip],
            markers: [
              CameraEventMarker(
                id: 'mm-1',
                category: CameraDetectionCategory.motion,
                smartType: 'basic',
                startUs: blockStart
                    .add(const Duration(minutes: 1))
                    .microsecondsSinceEpoch,
                endUs: blockStart
                    .add(const Duration(minutes: 2))
                    .microsecondsSinceEpoch,
                peakTsUs: blockStart
                    .add(const Duration(minutes: 1))
                    .microsecondsSinceEpoch,
              ),
              CameraEventMarker(
                id: 'mm-2',
                category: CameraDetectionCategory.motion,
                smartType: 'basic',
                startUs: blockStart
                    .add(const Duration(minutes: 4))
                    .microsecondsSinceEpoch,
                endUs: blockStart
                    .add(const Duration(minutes: 5))
                    .microsecondsSinceEpoch,
                peakTsUs: blockStart
                    .add(const Duration(minutes: 4))
                    .microsecondsSinceEpoch,
              ),
              CameraEventMarker(
                id: 'sm-p1',
                category: CameraDetectionCategory.package,
                smartType: 'smart',
                startUs: smartClip.startUs,
                endUs: smartClip.endUs,
                peakTsUs: smartClip.peakTsUs,
              ),
            ],
            counts: const {'smart': 1, 'basic': 2, 'all': 3},
          ),
        );

        await tester.pumpWidget(
          _host(
            Scaffold(
              body: CameraRecordingsTimeline(
                cameraId: _cam1Id,
                state: smartTimelineState,
                snapshotQueue: queue,
                now: _fixedNow,
                onSelectDay: (_) {},
                onSelectBlock: (_) {},
                onJumpToNextAfter: (_) {},
                onRetry: () {},
                onSelectClip: (c) => selectedClip = c,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(
          find.byKey(const ValueKey<String>('camera_recordings_tab_timeline')),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey<String>('camera_timeline_smart_strip')),
          findsOneWidget,
        );
        expect(find.text('Smart Detections'), findsOneWidget);
        await tester.tap(
          find.byKey(const ValueKey<String>('camera_smart_strip_item_sc-1')),
        );
        await tester.pump();
        expect(selectedClip?.id, 'sc-1');

        // Smart badge ("Package") appears before basic badge ("Motion ×2") in reading order.
        final pkgPos = tester.getTopLeft(find.text('Package').last);
        final motPos = tester.getTopLeft(find.text('Motion ×2'));
        expect(
          pkgPos.dy < motPos.dy ||
              (pkgPos.dy == motPos.dy && pkgPos.dx < motPos.dx),
          isTrue,
        );

        // 3. Unsupported server falls back to Timeline with calm notice banner.
        final unsupportedState = CameraRecordingsState(
          selectedDay: DateTime(_fixedNow.year, _fixedNow.month, _fixedNow.day),
          coverage: coverage,
          clipsSupported: false,
        );
        await tester.pumpWidget(
          _host(
            Scaffold(
              body: CameraRecordingsTimeline(
                cameraId: _cam1Id,
                state: unsupportedState,
                snapshotQueue: queue,
                now: _fixedNow,
                onSelectDay: (_) {},
                onSelectBlock: (_) {},
                onJumpToNextAfter: (_) {},
                onRetry: () {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey<String>('camera_clips_unsupported_banner')),
          findsOneWidget,
        );
        expect(
          find.text(
            'Object detections & smart clips require the latest server update — showing raw recordings.',
          ),
          findsOneWidget,
        );
        expect(find.text('Recorded, 15 min'), findsOneWidget);
      },
    );
  });
}
