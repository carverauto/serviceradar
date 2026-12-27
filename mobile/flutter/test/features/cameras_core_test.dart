import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/core/network/api_auth.dart';
import 'package:serviceradar_mobile/core/network/http_transport.dart';
import 'package:serviceradar_mobile/core/network/serviceradar_api.dart';
import 'package:serviceradar_mobile/core/storage/installation_store.dart';
import 'package:serviceradar_mobile/features/cameras/camera_api.dart';
import 'package:serviceradar_mobile/features/cameras/camera_detection_overlay.dart';
import 'package:serviceradar_mobile/features/cameras/camera_live_controller.dart';
import 'package:serviceradar_mobile/features/cameras/camera_models.dart';
import 'package:serviceradar_mobile/features/cameras/camera_ptz_controller.dart';
import 'package:serviceradar_mobile/features/cameras/camera_recordings_controller.dart';
import 'package:serviceradar_mobile/features/cameras/camera_recordings_timeline.dart';
import 'package:serviceradar_mobile/features/cameras/camera_snapshot_queue.dart';

const _baseUriString = 'https://monitor.example.invalid';
const _camId = '00000000-0000-4000-8000-000000000101';
const _profileId = '00000000-0000-4000-8000-000000000201';
const _relayId = '00000000-0000-4000-8000-000000000301';
const _viewerId = '00000000-0000-4000-8000-000000000401';
const _blockId1 = '00000000-0000-4000-8000-000000000501';
const _blockId2 = '00000000-0000-4000-8000-000000000502';

MobileHttpResponse _jsonResponse(
  int statusCode,
  Object body, {
  Map<String, String> headers = const {},
}) {
  return MobileHttpResponse(
    statusCode: statusCode,
    headers: {'content-type': 'application/json', ...headers},
    bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(body))),
  );
}

MobileHttpResponse _bytesResponse(
  int statusCode,
  List<int> bytes, {
  Map<String, String> headers = const {},
}) {
  return MobileHttpResponse(
    statusCode: statusCode,
    headers: {'content-type': 'image/jpeg', ...headers},
    bodyBytes: Uint8List.fromList(bytes),
  );
}

class _FakeHttpClient implements MobileHttpClient {
  _FakeHttpClient(this.handler);

  final Future<MobileHttpResponse> Function(MobileHttpRequest request) handler;
  final List<MobileHttpRequest> requests = [];

  @override
  Future<MobileHttpResponse> send(MobileHttpRequest request) {
    requests.add(request);
    return handler(request);
  }

  @override
  void close() {}
}

class _RefreshingApiAuth implements ApiAuth {
  int refreshes = 0;
  String _token = 'expired-synthetic-token';

  @override
  Future<T> run<T>(Future<T> Function(String accessToken) action) async {
    try {
      return await action(_token);
    } on MobileHttpException catch (error) {
      if (error.statusCode != 401) rethrow;
      refreshes++;
      _token = 'fresh-synthetic-token';
      return action(_token);
    }
  }
}

class _FakePeer implements CameraWebRtcPeer {
  final List<CameraIceCandidate> addedRemoteCandidates = [];
  bool disposed = false;
  void Function(CameraIceCandidate)? onLocalCandidate;
  void Function(String)? onConnectionState;
  void Function()? onFirstFrame;
  void Function()? onAudioTrack;
  String? receivedOfferSdp;
  List<CameraIceServer> receivedIceServers = const [];
  final List<bool> audioMutedCalls = [];
  bool? audioMutedAtOffer;

  @override
  Future<String> acceptOfferAndCreateAnswer({
    required String offerSdp,
    required List<CameraIceServer> iceServers,
    required void Function(CameraIceCandidate) onLocalCandidate,
    required void Function(String connectionState) onConnectionState,
    required void Function() onFirstFrame,
    required void Function() onAudioTrack,
  }) async {
    this.onAudioTrack = onAudioTrack;
    receivedOfferSdp = offerSdp;
    receivedIceServers = iceServers;
    audioMutedAtOffer = audioMutedCalls.isEmpty ? null : audioMutedCalls.last;
    this.onLocalCandidate = onLocalCandidate;
    this.onConnectionState = onConnectionState;
    this.onFirstFrame = onFirstFrame;
    return 'v=0\r\no=- 1 1 IN IP4 192.0.2.1\r\ns=answer\r\n';
  }

  @override
  Future<void> addRemoteCandidate(CameraIceCandidate candidate) async {
    addedRemoteCandidates.add(candidate);
  }

  @override
  Future<void> setAudioMuted(bool muted) async {
    audioMutedCalls.add(muted);
  }

  @override
  Widget buildVideoView({BoxFit fit = BoxFit.contain}) =>
      const SizedBox.shrink();

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

class _FakePeerFactory implements CameraWebRtcPeerFactory {
  final List<_FakePeer> created = [];

  @override
  Future<CameraWebRtcPeer> create() async {
    final peer = _FakePeer();
    created.add(peer);
    return peer;
  }
}

CameraApi _makeApi(
  _FakeHttpClient http, {
  ApiAuth auth = const StaticApiAuth('synthetic-token'),
  Future<T> Function<T>(Future<T> Function() action)? requestGate,
  Future<({Map<String, Object?> snapshot, DateTime cachedAt})?> Function()?
  loadDiskCache,
  Future<void> Function(Map<String, Object?> snapshot, DateTime cachedAt)?
  saveDiskCache,
  Future<void> Function()? clearDiskCache,
  DateTime Function()? now,
}) {
  final baseUri = Uri.parse(_baseUriString);
  return CameraApi(
    api: ServiceRadarApi(httpClient: http, requestGate: requestGate, now: now),
    httpClient: http,
    baseUri: baseUri,
    auth: auth,
    requestGate: requestGate,
    loadDiskCache: loadDiskCache,
    saveDiskCache: saveDiskCache,
    clearDiskCache: clearDiskCache,
    now: now,
  );
}

void main() {
  group('Camera models', () {
    test('parses CameraSource with stream profiles and helpers', () {
      final camera = CameraSource.fromJson({
        'id': _camId,
        'display_name': 'North entrance',
        'device_uid': 'sr:cam-001',
        'vendor': 'SyntheticCam',
        'vendor_camera_id': 'vc-1',
        'availability_status': 'available',
        'lifecycle_state': 'active',
        'site': 'Main campus',
        'stream_profiles': [
          {
            'id': _profileId,
            'profile_name': 'low',
            'codec_hint': 'h264',
            'container_hint': 'fmp4',
            'rtsp_transport': 'tcp',
            'vendor_profile_id': 'sub',
          },
        ],
      });

      expect(camera.effectiveName, 'North entrance');
      expect(camera.isOnline, isTrue);
      expect(camera.isOffline, isFalse);
      expect(camera.isRetired, isFalse);
      expect(camera.primaryProfileId, _profileId);
      expect(camera.streamProfiles.single.codecHint, 'h264');

      final fallbackName = CameraSource.fromJson({
        'id': _camId,
        'display_name': '   ',
        'vendor_camera_id': 'bay-2-cam',
        'lifecycle_state': 'retired',
        'availability_status': 'available',
      });
      expect(fallbackName.effectiveName, 'bay-2-cam');
      expect(fallbackName.isRetired, isTrue);
      expect(fallbackName.isOnline, isFalse);
    });

    test('parses relay, WebRTC, and ICE shapes', () {
      final relay = CameraRelaySession.fromJson({
        'data': {
          'id': _relayId,
          'camera_source_id': _camId,
          'stream_profile_id': _profileId,
          'status': 'active',
          'playback_state': 'ready',
          'webrtc_enabled': true,
          'webrtc_ice_servers': [
            {
              'urls': ['stun:stun.example.invalid:3478'],
              'username': 'u1',
              'credential': 'c1',
            },
          ],
          'lease_expires_at': '2026-12-25T18:00:00Z',
        },
      });
      expect(relay.webrtcEnabled, isTrue);
      expect(relay.playbackState, 'ready');
      expect(relay.iceServers.single.toPeerConfigMap(), {
        'urls': ['stun:stun.example.invalid:3478'],
        'username': 'u1',
        'credential': 'c1',
      });

      final webrtc = CameraWebRtcSession.fromJson({
        'data': {
          'relay_session_id': _relayId,
          'viewer_session_id': _viewerId,
          'offer_sdp': 'v=0\r\n',
          'ice_gathering_state': 'gathering',
          'remote_ice_candidates': [
            {
              'candidate': 'candidate:1 1 UDP 1 192.0.2.10 5000 typ host',
              'sdpMid': '0',
              'sdpMLineIndex': 0,
            },
          ],
        },
      });
      expect(webrtc.viewerSessionId, _viewerId);
      expect(webrtc.remoteIceCandidates.single.sdpMid, '0');
    });

    test('parses timeline coverage and guards playback window secrets', () {
      final coverage = CameraTimelineCoverage.fromJson({
        'data': {
          'camera_source_id': _camId,
          'from_us': 1000000,
          'to_us': 10000000,
          'scheduled_continuous?': true,
          'blocks': [
            {
              'id': _blockId1,
              'entry_id': _blockId1,
              'camera_source_id': _camId,
              'timeline_start_us': 1000000,
              'timeline_end_us': 4000000,
              'playable?': true,
              'provisional?': false,
              'reanchored?': true,
              'copy_state': 'local_only',
            },
          ],
          'gaps': [
            {
              'id': 'gap-1',
              'start_us': 4000000,
              'effective_end_us': 7000000,
              'reason': 'camera_offline',
              'open?': true,
            },
          ],
          'buckets': [
            {
              'index': 0,
              'start_us': 1000000,
              'end_us': 4000000,
              'state': 'recorded',
              'states': ['recorded'],
              'block_count': 1,
              'gap_count': 0,
              'gap_reasons': <String>[],
            },
          ],
        },
      });

      expect(coverage.scheduledContinuous, isTrue);
      expect(coverage.blocks.single.playable, isTrue);
      expect(coverage.blocks.single.reanchored, isTrue);
      expect(coverage.blocks.single.duration, const Duration(seconds: 3));
      expect(coverage.gaps.single.isOpen, isTrue);
      expect(coverage.gaps.single.humanReason, 'Camera offline');
      expect(coverage.buckets.single.state, 'recorded');

      final window = CameraPlaybackWindow.fromJson({
        'data': {
          'playlist_path':
              '/api/mobile/v1/media/cameras/$_camId/playlist.m3u8?media_token=secret-ticket-xyz',
          'expires_at': '2026-12-25T18:10:00Z',
          'from_us': 1000000,
          'to_us': 601000000,
        },
      });
      expect(window.toString(), isNot(contains('secret-ticket-xyz')));
      expect(window.toString(), isNot(contains('playlist.m3u8')));
      expect(
        window.resolvePlaylistUri(Uri.parse(_baseUriString)).toString(),
        '$_baseUriString/api/mobile/v1/media/cameras/$_camId/playlist.m3u8?media_token=secret-ticket-xyz',
      );

      final badWindow = CameraPlaybackWindow(
        playlistPath: '//evil.example.invalid/playlist.m3u8',
        expiresAt: _epoch,
        fromUs: 0,
        toUs: 1000,
      );
      expect(badWindow.resolvePlaylistUri(Uri.parse(_baseUriString)), isNull);
    });
  });

  group('CameraApi', () {
    test('listCameras quotes SRQL safely and surfaces HTTP 400', () async {
      var reject = false;
      final http = _FakeHttpClient((request) async {
        if (reject) {
          return _jsonResponse(400, {'error': 'bad_query'});
        }
        return _jsonResponse(200, {
          'results': [
            {
              'id': _camId,
              'display_name': 'Loading bay 2',
              'availability_status': 'available',
            },
          ],
          'pagination': {'next_cursor': 'cursor-2'},
        });
      });

      final api = _makeApi(http);
      final page = await api.listCameras(
        search: 'North bay "2"',
        vendor: 'Synthetic',
        availability: 'unavailable',
        limit: 25,
      );

      final firstBody =
          jsonDecode(utf8.decode(http.requests.single.body!)) as Map;
      expect(firstBody['query'], contains(r'display_name:"%North bay \"2\"%"'));
      expect(firstBody['query'], contains('sort:display_name:asc,id:asc'));
      expect(firstBody['query'], contains('vendor:"Synthetic"'));
      expect(
        firstBody['query'],
        contains(
          'availability_status:("unavailable","offline","unreachable",'
          '"down","error","missing")',
        ),
      );
      expect(page.cameras.single.effectiveName, 'Loading bay 2');
      expect(page.nextCursor, 'cursor-2');

      reject = true;
      await expectLater(
        api.listCameras(search: 'Bay', limit: 25),
        throwsA(isA<CameraApiException>()),
      );
      expect(http.requests.length, 2);
    });

    test('fetchSnapshot parses 200, 404, 409, and 503 responses', () async {
      var mode = 0;
      final http = _FakeHttpClient((request) async {
        return switch (mode) {
          0 => _bytesResponse(
            200,
            const [0xFF, 0xD8, 0xFF],
            headers: {
              'x-camera-captured-at': '2026-12-25T18:00:00Z',
              'x-camera-image-source': 'live_cache',
            },
          ),
          1 => _jsonResponse(
            404,
            {
              'error': 'snapshot_not_available',
              'reason': 'pending',
              'availability_status': 'available',
            },
            headers: {'retry-after': '7'},
          ),
          2 => _jsonResponse(409, {'error': 'camera_retired'}),
          _ => _jsonResponse(
            503,
            {'error': 'snapshot_unavailable'},
            headers: {'retry-after': '12'},
          ),
        };
      });

      final api = _makeApi(http);

      final img = await api.fetchSnapshot(_camId);
      expect(img, isA<CameraSnapshotImage>());
      expect((img as CameraSnapshotImage).imageSource, 'live_cache');

      mode = 1;
      final na = await api.fetchSnapshot(_camId);
      expect(na, isA<CameraSnapshotNotAvailable>());
      expect(
        (na as CameraSnapshotNotAvailable).retryAfter,
        const Duration(seconds: 7),
      );

      mode = 2;
      expect(await api.fetchSnapshot(_camId), isA<CameraSnapshotRetired>());

      mode = 3;
      final err = await api.fetchSnapshot(_camId);
      expect(err, isA<CameraSnapshotError>());
      expect(
        (err as CameraSnapshotError).retryAfter,
        const Duration(seconds: 12),
      );
    });

    test('batches WebRTC candidates into chunks of at most 32', () async {
      final http = _FakeHttpClient(
        (_) async => _jsonResponse(200, {'data': {}}),
      );
      final api = _makeApi(http);

      final candidates = List.generate(
        65,
        (i) => CameraIceCandidate(
          candidate: 'candidate:$i 1 UDP 1 192.0.2.10 ${5000 + i} typ host',
          sdpMid: '0',
          sdpMLineIndex: 0,
        ),
      );

      await api.addWebRtcCandidates(_relayId, _viewerId, candidates);

      expect(http.requests.length, 3);
      final b1 = jsonDecode(utf8.decode(http.requests[0].body!)) as Map;
      final b2 = jsonDecode(utf8.decode(http.requests[1].body!)) as Map;
      final b3 = jsonDecode(utf8.decode(http.requests[2].body!)) as Map;
      expect((b1['candidates'] as List).length, 32);
      expect((b2['candidates'] as List).length, 32);
      expect(b3.containsKey('candidate'), isTrue);
    });

    test(
      'openRelaySession falls back to stream_profile_id on HTTP 400',
      () async {
        final http = _FakeHttpClient((request) async {
          final body = jsonDecode(utf8.decode(request.body!)) as Map;
          if (body.containsKey('tile')) {
            return _jsonResponse(400, {'error': 'invalid_request'});
          }
          return _jsonResponse(201, {
            'data': {
              'id': _relayId,
              'camera_source_id': _camId,
              'stream_profile_id': _profileId,
              'status': 'active',
              'playback_state': 'ready',
              'webrtc_enabled': true,
            },
          });
        });

        final api = _makeApi(http);
        final relay = await api.openRelaySession(
          _camId,
          tileWidth: 640,
          tileHeight: 360,
          streamProfileId: _profileId,
        );

        expect(http.requests.length, 2);
        expect(relay.id, _relayId);
      },
    );

    test(
      'fetchTimeline sends exact from_us/to_us/bucket_count params',
      () async {
        final http = _FakeHttpClient(
          (_) async => _jsonResponse(200, {
            'data': {
              'camera_source_id': _camId,
              'from_us': 1000,
              'to_us': 5000,
              'blocks': <Object>[],
              'gaps': <Object>[],
              'buckets': <Object>[],
            },
          }),
        );
        final api = _makeApi(http);
        await api.fetchTimeline(
          _camId,
          fromUs: 1000,
          toUs: 5000,
          streamProfileId: _profileId,
          bucketCount: 96,
        );

        final uri = http.requests.single.uri;
        expect(uri.path, '/api/cameras/$_camId/timeline');
        expect(uri.queryParameters, {
          'from_us': '1000',
          'to_us': '5000',
          'bucket_count': '96',
          'stream_profile_id': _profileId,
        });
      },
    );

    test(
      'auto-refreshes token on 401 via ApiAuth and honors requestGate',
      () async {
        var gateCalls = 0;
        final auth = _RefreshingApiAuth();
        final http = _FakeHttpClient((request) async {
          if (request.headers['authorization'] ==
              'Bearer expired-synthetic-token') {
            return _jsonResponse(401, {'error': 'unauthorized'});
          }
          return _jsonResponse(200, {
            'data': {
              'id': _relayId,
              'camera_source_id': _camId,
              'status': 'active',
              'playback_state': 'ready',
              'webrtc_enabled': true,
            },
          });
        });

        final api = _makeApi(
          http,
          auth: auth,
          requestGate: <T>(Future<T> Function() action) {
            gateCalls++;
            return action();
          },
        );
        final relay = await api.getRelaySession(_relayId);

        expect(auth.refreshes, 1);
        expect(gateCalls, 2);
        expect(relay.id, _relayId);
      },
    );

    test(
      'fetchBlockThumbnail requests .jpg path with image/jpeg accept header',
      () async {
        final http = _FakeHttpClient(
          (_) async => _bytesResponse(200, const [0xFF, 0xD8, 0xFF]),
        );
        final api = _makeApi(http);

        final bytes = await api.fetchBlockThumbnail(_camId, _blockId1);

        expect(bytes, isNotNull);
        expect(bytes, Uint8List.fromList(const [0xFF, 0xD8, 0xFF]));
        expect(
          http.requests.single.uri.path,
          '/api/cameras/$_camId/timeline/thumbnails/block/$_blockId1.jpg',
        );
        expect(http.requests.single.headers['accept'], 'image/jpeg');
      },
    );
  });

  group('CameraSnapshotQueue', () {
    test('caps concurrency at 4, honors Retry-After, and caches LRU', () async {
      var now = DateTime.utc(2026, 12, 25, 18, 0, 0);
      var concurrent = 0;
      var maxSeen = 0;
      final completers = <String, Completer<MobileHttpResponse>>{};

      final http = _FakeHttpClient((request) async {
        final id = request.uri.pathSegments[2];
        if (id == 'retry-cam') {
          return _jsonResponse(
            404,
            {'error': 'snapshot_not_available', 'reason': 'pending'},
            headers: {'retry-after': '10'},
          );
        }
        concurrent++;
        if (concurrent > maxSeen) maxSeen = concurrent;
        final c = completers.putIfAbsent(id, Completer.new);
        final res = await c.future;
        concurrent--;
        return res;
      });

      final queue = CameraSnapshotQueue(
        api: _makeApi(http, now: () => now),
        maxConcurrent: 4,
        maxEntries: 3,
        now: () => now,
      );

      final futures = [
        for (var i = 0; i < 6; i++) queue.requestSnapshot('cam-$i'),
      ];
      await Future<void>.delayed(Duration.zero);
      expect(maxSeen, 4);
      expect(queue.activeRequestCount, 4);

      for (var i = 0; i < 6; i++) {
        completers
            .putIfAbsent('cam-$i', Completer.new)
            .complete(_bytesResponse(200, [i]));
        await Future<void>.delayed(Duration.zero);
      }
      await Future.wait(futures);
      expect(maxSeen, 4);
      expect(queue.cacheSize, 3);

      // Retry-After blocks premature refetch until clock advances.
      final firstNa = await queue.requestSnapshot('retry-cam');
      expect(firstNa, isA<CameraSnapshotNotAvailable>());
      final requestsBefore = http.requests.length;

      now = now.add(const Duration(seconds: 5));
      await queue.requestSnapshot('retry-cam');
      expect(http.requests.length, requestsBefore);

      now = now.add(const Duration(seconds: 6));
      await queue.requestSnapshot('retry-cam');
      expect(http.requests.length, requestsBefore + 1);

      queue.clear();
      expect(queue.cacheSize, 0);
      queue.dispose();
    });

    test('requestBlockThumbnail retries after transient null, error, or empty bytes', () async {
      var attempt = 0;
      final http = _FakeHttpClient((_) async {
        attempt++;
        if (attempt == 1) return _jsonResponse(404, {'error': 'missing'});
        if (attempt == 2) return _bytesResponse(200, const []);
        if (attempt == 3) {
          throw const MobileHttpException(kind: MobileHttpErrorKind.offline);
        }
        return _bytesResponse(200, const [0xFF, 0xD8, 0xFF]);
      });

      final queue = CameraSnapshotQueue(api: _makeApi(http));
      addTearDown(queue.dispose);

      expect(await queue.requestBlockThumbnail(_camId, _blockId1), isNull);
      expect(await queue.requestBlockThumbnail(_camId, _blockId1), isNull);
      expect(await queue.requestBlockThumbnail(_camId, _blockId1), isNull);
      expect(queue.cachedBlockThumbnail(_camId, _blockId1), isNull);

      final recovered = await queue.requestBlockThumbnail(_camId, _blockId1);
      expect(recovered, Uint8List.fromList(const [0xFF, 0xD8, 0xFF]));
      expect(queue.cachedBlockThumbnail(_camId, _blockId1), recovered);
      expect(attempt, 4);
    });
  });

  group('CameraLiveController', () {
    test(
      'happy path connects, deduplicates ICE, and closes exact-once',
      () async {
        var viewerCloses = 0;
        var relayCloses = 0;
        var submittedAnswer = false;
        final peerFactory = _FakePeerFactory();
        final registry = CameraLiveSessionRegistry();

        final http = _FakeHttpClient((request) async {
          final path = request.uri.path;
          if (request.method == 'POST' &&
              path == '/api/camera-relay-sessions') {
            return _jsonResponse(201, {
              'data': {
                'id': _relayId,
                'camera_source_id': _camId,
                'status': 'active',
                'playback_state': 'ready',
                'webrtc_enabled': true,
              },
            });
          }
          if (request.method == 'POST' && path.endsWith('/webrtc/session')) {
            return _jsonResponse(201, {
              'data': {
                'relay_session_id': _relayId,
                'viewer_session_id': _viewerId,
                'offer_sdp': 'v=0\r\ns=offer\r\n',
                'ice_gathering_state': 'gathering',
                'remote_ice_candidates': [
                  {
                    'candidate':
                        'candidate:dup 1 UDP 1 192.0.2.2 5000 typ host',
                  },
                ],
              },
            });
          }
          if (request.method == 'POST' && path.endsWith('/answer')) {
            submittedAnswer = true;
            return _jsonResponse(200, {
              'data': {
                'relay_session_id': _relayId,
                'viewer_session_id': _viewerId,
                'ice_gathering_state': 'complete',
                'remote_ice_candidates': [
                  {
                    'candidate':
                        'candidate:dup 1 UDP 1 192.0.2.2 5000 typ host',
                  },
                  {
                    'candidate':
                        'candidate:new 1 UDP 1 192.0.2.3 5001 typ host',
                  },
                ],
              },
            });
          }
          if (request.method == 'DELETE' && path.contains('/webrtc/session/')) {
            viewerCloses++;
            return _jsonResponse(200, {'data': {}});
          }
          if (request.method == 'POST' && path.endsWith('/close')) {
            relayCloses++;
            return _jsonResponse(200, {
              'data': {
                'id': _relayId,
                'camera_source_id': _camId,
                'status': 'closed',
                'playback_state': 'closed',
                'webrtc_enabled': true,
              },
            });
          }
          return _jsonResponse(200, {'data': {}});
        });

        final controller = CameraLiveController(
          api: _makeApi(http),
          cameraSourceId: _camId,
          peerFactory: peerFactory,
          registry: registry,
          relayPollInterval: const Duration(milliseconds: 5),
          candidatePollInterval: const Duration(milliseconds: 5),
          liveResetDuration: const Duration(milliseconds: 20),
        );

        await controller.start(
          tileWidth: 1280,
          tileHeight: 720,
          isMetered: true,
        );
        expect(submittedAnswer, isTrue);
        expect(controller.state.resolutionLabel, '640x360');

        final peer = peerFactory.created.single;
        // Duplicate remote candidate was filtered out.
        expect(peer.addedRemoteCandidates.length, 2);

        peer.onConnectionState?.call('connected');
        peer.onFirstFrame?.call();
        expect(controller.state.phase, CameraLivePhase.live);
        expect(controller.state.hasFirstFrame, isTrue);
        expect(registry.activeCount, 1);

        // Calling stop, onBackground, and dispose closes viewer & relay exact-once.
        await controller.stop();
        await controller.onBackground();
        controller.dispose();

        expect(viewerCloses, 1);
        expect(relayCloses, 1);
        expect(peer.disposed, isTrue);
        expect(registry.activeCount, 0);
      },
    );

    test('webrtc_enabled=false closes relay and enters liveOff', () async {
      var relayCloses = 0;
      final registry = CameraLiveSessionRegistry();
      final http = _FakeHttpClient((request) async {
        if (request.method == 'POST' &&
            request.uri.path == '/api/camera-relay-sessions') {
          return _jsonResponse(201, {
            'data': {
              'id': _relayId,
              'camera_source_id': _camId,
              'status': 'active',
              'playback_state': 'ready',
              'webrtc_enabled': false,
            },
          });
        }
        if (request.method == 'POST' && request.uri.path.endsWith('/close')) {
          relayCloses++;
          return _jsonResponse(200, {
            'data': {
              'id': _relayId,
              'camera_source_id': _camId,
              'status': 'closed',
              'playback_state': 'closed',
              'webrtc_enabled': false,
            },
          });
        }
        return _jsonResponse(200, {});
      });

      final controller = CameraLiveController(
        api: _makeApi(http),
        cameraSourceId: _camId,
        peerFactory: _FakePeerFactory(),
        registry: registry,
      );

      await controller.start(tileWidth: 640, tileHeight: 360);
      expect(controller.state.phase, CameraLivePhase.liveOff);
      expect(
        controller.state.detailMessage,
        'Live view is turned off on this installation.',
      );
      expect(relayCloses, 1);
      expect(registry.activeCount, 0);
      controller.dispose();
    });

    test(
      'retries relay_session_activating and retries failed close once',
      () async {
        var webrtcAttempts = 0;
        var closeAttempts = 0;
        final http = _FakeHttpClient((request) async {
          final path = request.uri.path;
          if (request.method == 'POST' &&
              path == '/api/camera-relay-sessions') {
            return _jsonResponse(201, {
              'data': {
                'id': _relayId,
                'camera_source_id': _camId,
                'status': 'active',
                'playback_state': 'ready',
                'webrtc_enabled': true,
              },
            });
          }
          if (request.method == 'POST' && path.endsWith('/webrtc/session')) {
            webrtcAttempts++;
            if (webrtcAttempts < 3) {
              return _jsonResponse(409, {'error': 'relay_session_activating'});
            }
            return _jsonResponse(201, {
              'data': {
                'relay_session_id': _relayId,
                'viewer_session_id': _viewerId,
                'offer_sdp': 'v=0\r\ns=offer\r\n',
                'ice_gathering_state': 'complete',
              },
            });
          }
          if (request.method == 'POST' && path.endsWith('/answer')) {
            return _jsonResponse(200, {
              'data': {
                'relay_session_id': _relayId,
                'viewer_session_id': _viewerId,
                'ice_gathering_state': 'complete',
              },
            });
          }
          if (request.method == 'POST' && path.endsWith('/close')) {
            closeAttempts++;
            if (closeAttempts == 1) {
              return _jsonResponse(503, {'error': 'temporary'});
            }
            return _jsonResponse(200, {
              'data': {
                'id': _relayId,
                'camera_source_id': _camId,
                'status': 'closed',
                'playback_state': 'closed',
                'webrtc_enabled': true,
              },
            });
          }
          return _jsonResponse(200, {'data': {}});
        });

        final controller = CameraLiveController(
          api: _makeApi(http),
          cameraSourceId: _camId,
          peerFactory: _FakePeerFactory(),
          registry: CameraLiveSessionRegistry(),
          activatingRetryDelay: const Duration(milliseconds: 5),
        );

        await controller.start(tileWidth: 640, tileHeight: 360);
        expect(webrtcAttempts, 3);
        await controller.stop();
        expect(closeAttempts, 2);
        controller.dispose();
      },
    );

    test('enforces registry budget limit and metered cap', () {
      expect(
        CameraLiveController.effectiveTileSize(
          width: 1920,
          height: 1080,
          isMetered: true,
        ),
        (width: 640, height: 360),
      );

      final registry = CameraLiveSessionRegistry(maxLocalSessions: 2);
      final owners = [Object(), Object(), Object()];
      expect(registry.tryAcquire(owners[0]), isTrue);
      expect(registry.tryAcquire(owners[1]), isTrue);
      expect(registry.tryAcquire(owners[2]), isFalse);
      registry.release(owners[0]);
      expect(registry.tryAcquire(owners[2]), isTrue);
    });

    test(
      'backs off 3 times on pending timeout and closes late relay',
      () async {
        var openCount = 0;
        var closeCount = 0;
        final lateOpen = Completer<MobileHttpResponse>();

        final http = _FakeHttpClient((request) async {
          final path = request.uri.path;
          if (request.method == 'POST' &&
              path == '/api/camera-relay-sessions') {
            openCount++;
            if (openCount == 99) return lateOpen.future;
            return _jsonResponse(201, {
              'data': {
                'id': 'relay-$openCount',
                'camera_source_id': _camId,
                'status': 'opening',
                'playback_state': 'pending',
                'webrtc_enabled': true,
              },
            });
          }
          if (request.method == 'GET' &&
              path.startsWith('/api/camera-relay-sessions/')) {
            return _jsonResponse(200, {
              'data': {
                'id': path.split('/').last,
                'camera_source_id': _camId,
                'status': 'opening',
                'playback_state': 'pending',
                'webrtc_enabled': true,
              },
            });
          }
          if (request.method == 'POST' && path.endsWith('/close')) {
            closeCount++;
            return _jsonResponse(200, {
              'data': {
                'id': 'relay-closed',
                'camera_source_id': _camId,
                'status': 'closed',
                'playback_state': 'closed',
                'webrtc_enabled': true,
              },
            });
          }
          return _jsonResponse(200, {});
        });

        final controller = CameraLiveController(
          api: _makeApi(http),
          cameraSourceId: _camId,
          peerFactory: _FakePeerFactory(),
          registry: CameraLiveSessionRegistry(),
          relayPollInterval: const Duration(milliseconds: 5),
          relayReadyTimeout: const Duration(milliseconds: 10),
          reconnectDelays: const [
            Duration(milliseconds: 5),
            Duration(milliseconds: 10),
            Duration(milliseconds: 15),
          ],
        );

        await controller.start(tileWidth: 640, tileHeight: 360);
        expect(openCount, 4); // initial + 3 reconnect attempts
        expect(closeCount, 4); // each opened relay closed exactly once
        expect(controller.state.phase, CameraLivePhase.ended);
        expect(controller.state.canRetry, isTrue);
        controller.dispose();
      },
    );

    test('closes a relay returned after stop()', () async {
      final openCompleter = Completer<MobileHttpResponse>();
      var closeCount = 0;

      final http = _FakeHttpClient((request) async {
        final path = request.uri.path;
        if (request.method == 'POST' && path == '/api/camera-relay-sessions') {
          return openCompleter.future;
        }
        if (request.method == 'POST' && path.endsWith('/close')) {
          closeCount++;
          return _jsonResponse(200, {
            'data': {
              'id': _relayId,
              'camera_source_id': _camId,
              'status': 'closed',
              'playback_state': 'closed',
              'webrtc_enabled': true,
            },
          });
        }
        return _jsonResponse(200, {});
      });

      final controller = CameraLiveController(
        api: _makeApi(http),
        cameraSourceId: _camId,
        peerFactory: _FakePeerFactory(),
        registry: CameraLiveSessionRegistry(),
      );

      final startFuture = controller.start(tileWidth: 640, tileHeight: 360);
      await Future<void>.delayed(Duration.zero);
      await controller.stop();
      openCompleter.complete(
        _jsonResponse(201, {
          'data': {
            'id': _relayId,
            'camera_source_id': _camId,
            'status': 'active',
            'playback_state': 'ready',
            'webrtc_enabled': true,
          },
        }),
      );
      await startFuture;

      expect(closeCount, 1);
      controller.dispose();
    });

    test(
      'transient disconnected recovers within grace period without reconnect',
      () async {
        var relayOpens = 0;
        var viewerCloses = 0;
        var relayCloses = 0;
        final peerFactory = _FakePeerFactory();

        final http = _FakeHttpClient((request) async {
          final path = request.uri.path;
          if (request.method == 'POST' &&
              path == '/api/camera-relay-sessions') {
            relayOpens++;
            return _jsonResponse(201, {
              'data': {
                'id': 'relay-$relayOpens',
                'camera_source_id': _camId,
                'status': 'active',
                'playback_state': 'ready',
                'webrtc_enabled': true,
              },
            });
          }
          if (request.method == 'POST' && path.endsWith('/webrtc/session')) {
            return _jsonResponse(201, {
              'data': {
                'relay_session_id': 'relay-$relayOpens',
                'viewer_session_id': 'viewer-$relayOpens',
                'offer_sdp': 'v=0\r\ns=offer\r\n',
                'ice_gathering_state': 'complete',
              },
            });
          }
          if (request.method == 'POST' && path.endsWith('/answer')) {
            return _jsonResponse(200, {
              'data': {'ice_gathering_state': 'complete'},
            });
          }
          if (request.method == 'DELETE' && path.contains('/webrtc/session/')) {
            viewerCloses++;
            return _jsonResponse(200, {'data': {}});
          }
          if (request.method == 'POST' && path.endsWith('/close')) {
            relayCloses++;
            return _jsonResponse(200, {'data': {}});
          }
          return _jsonResponse(200, {'data': {}});
        });

        final controller = CameraLiveController(
          api: _makeApi(http),
          cameraSourceId: _camId,
          peerFactory: peerFactory,
          registry: CameraLiveSessionRegistry(),
          disconnectGracePeriod: const Duration(milliseconds: 60),
          reconnectDelays: const [Duration(milliseconds: 10)],
        );

        await controller.start(tileWidth: 640, tileHeight: 360);
        final peer = peerFactory.created.single;
        peer.onConnectionState?.call('connected');
        peer.onFirstFrame?.call();
        expect(controller.state.phase, CameraLivePhase.live);
        expect(controller.state.statusLabel, 'Live');

        // Transient disconnect keeps peer alive and shows soft status.
        peer.onConnectionState?.call('disconnected');
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(controller.state.phase, CameraLivePhase.live);
        expect(controller.state.peer, same(peer));
        expect(controller.state.statusLabel, 'Reconnecting');
        expect(peer.disposed, isFalse);
        expect(viewerCloses, 0);
        expect(relayCloses, 0);

        // Recovering before grace expires cancels reconnect completely.
        peer.onConnectionState?.call('connected');
        await Future<void>.delayed(const Duration(milliseconds: 70));
        expect(controller.state.phase, CameraLivePhase.live);
        expect(controller.state.statusLabel, 'Live');
        expect(controller.state.detailMessage, isNull);
        expect(relayOpens, 1);
        expect(viewerCloses, 0);
        expect(relayCloses, 0);
        expect(peer.disposed, isFalse);

        controller.dispose();
      },
    );

    test(
      'sustained disconnected past grace period triggers reconnect',
      () async {
        var relayOpens = 0;
        var viewerCloses = 0;
        var relayCloses = 0;
        final peerFactory = _FakePeerFactory();

        final http = _FakeHttpClient((request) async {
          final path = request.uri.path;
          if (request.method == 'POST' &&
              path == '/api/camera-relay-sessions') {
            relayOpens++;
            return _jsonResponse(201, {
              'data': {
                'id': 'relay-$relayOpens',
                'camera_source_id': _camId,
                'status': 'active',
                'playback_state': 'ready',
                'webrtc_enabled': true,
              },
            });
          }
          if (request.method == 'POST' && path.endsWith('/webrtc/session')) {
            return _jsonResponse(201, {
              'data': {
                'relay_session_id': 'relay-$relayOpens',
                'viewer_session_id': 'viewer-$relayOpens',
                'offer_sdp': 'v=0\r\ns=offer\r\n',
                'ice_gathering_state': 'complete',
              },
            });
          }
          if (request.method == 'POST' && path.endsWith('/answer')) {
            return _jsonResponse(200, {
              'data': {'ice_gathering_state': 'complete'},
            });
          }
          if (request.method == 'DELETE' && path.contains('/webrtc/session/')) {
            viewerCloses++;
            return _jsonResponse(200, {'data': {}});
          }
          if (request.method == 'POST' && path.endsWith('/close')) {
            relayCloses++;
            return _jsonResponse(200, {'data': {}});
          }
          return _jsonResponse(200, {'data': {}});
        });

        final controller = CameraLiveController(
          api: _makeApi(http),
          cameraSourceId: _camId,
          peerFactory: peerFactory,
          registry: CameraLiveSessionRegistry(),
          disconnectGracePeriod: const Duration(milliseconds: 30),
          reconnectDelays: const [Duration(milliseconds: 10)],
        );

        await controller.start(tileWidth: 640, tileHeight: 360);
        final firstPeer = peerFactory.created.single;
        firstPeer.onConnectionState?.call('connected');
        firstPeer.onFirstFrame?.call();

        firstPeer.onConnectionState?.call('disconnected');
        final deadline = DateTime.now().add(const Duration(seconds: 2));
        while (relayOpens < 2 && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }

        expect(relayOpens, 2);
        expect(viewerCloses, 1);
        expect(relayCloses, 1);
        expect(firstPeer.disposed, isTrue);
        expect(peerFactory.created.length, 2);

        controller.dispose();
      },
    );
  });

  group('CameraRecordingsController', () {
    test('a prefetch from the previous clip never survives a clip switch', () async {
      final day = DateTime(2026, 12, 25);
      final dayStartUs = day.toUtc().microsecondsSinceEpoch;
      final b1Start = dayStartUs + const Duration(hours: 1).inMicroseconds;
      final b1End = dayStartUs + const Duration(hours: 2).inMicroseconds;
      final b2Start = dayStartUs + const Duration(hours: 3).inMicroseconds;
      final b2End = dayStartUs + const Duration(hours: 4).inMicroseconds;
      final held = <Completer<void>>[];
      final playbackFroms = <int>[];

      final http = _FakeHttpClient((request) async {
        if (request.method == 'GET' && request.uri.path.endsWith('/timeline')) {
          return _jsonResponse(200, {
            'data': {
              'camera_source_id': _camId,
              'from_us': dayStartUs,
              'to_us': DateTime(2026, 12, 26).toUtc().microsecondsSinceEpoch,
              'blocks': [
                {
                  'id': _blockId1,
                  'camera_source_id': _camId,
                  'timeline_start_us': b1Start,
                  'timeline_end_us': b1End,
                  'playable?': true,
                },
                {
                  'id': _blockId2,
                  'camera_source_id': _camId,
                  'timeline_start_us': b2Start,
                  'timeline_end_us': b2End,
                  'playable?': true,
                },
              ],
              'gaps': <Object>[],
              'buckets': <Object>[],
            },
          });
        }
        if (request.method == 'POST' &&
            request.uri.path.endsWith('/playback')) {
          final body = Map<String, Object?>.from(
            jsonDecode(utf8.decode(request.body!)) as Map,
          );
          final fromUs = body['from_us'] as int;
          playbackFroms.add(fromUs);
          if (playbackFroms.length > 1) {
            final gate = Completer<void>();
            held.add(gate);
            await gate.future;
          }
          return _jsonResponse(201, {
            'data': {
              'playlist_path':
                  '/api/mobile/v1/media/cameras/$_camId/playlist.m3u8?media_token=t-$fromUs',
              'expires_at': '2026-12-25T19:00:00Z',
              'from_us': fromUs,
              'to_us': body['to_us'] as int,
            },
          });
        }
        return _jsonResponse(404, {});
      });

      final controller = CameraRecordingsController(
        api: _makeApi(http),
        cameraSourceId: _camId,
        baseUri: Uri.parse(_baseUriString),
        initialDay: day,
      );
      await controller.loadDay(day);
      final first = await controller.playFrom(
        DateTime.fromMicrosecondsSinceEpoch(b1Start, isUtc: true),
      );
      expect(first, isNotNull);

      final prefetch = controller.prefetchNextWindowIfNeeded(
        const Duration(minutes: 9, seconds: 30),
      );
      await Future<void>.delayed(Duration.zero);
      final switching = controller.playFrom(
        DateTime.fromMicrosecondsSinceEpoch(b2Start, isUtc: true),
      );
      await Future<void>.delayed(Duration.zero);

      expect(controller.state.activeWindow, isNull);
      expect(controller.state.playlistUri, isNull);
      await controller.prefetchNextWindowIfNeeded(
        const Duration(minutes: 9, seconds: 45),
      );
      expect(playbackFroms, [b1Start, first!.toUs, b2Start]);

      held[0].complete();
      await prefetch;
      held[1].complete();
      final second = await switching;

      expect(second?.fromUs, b2Start);
      expect(controller.prefetchedWindow, isNull);
      expect(controller.activatePrefetchedWindow(), isFalse);
      expect(controller.state.activeWindow?.fromUs, b2Start);
      controller.dispose();
    });

    test('labels calendar days across a spring-forward transition', () {
      expect(
        calendarDaysBetween(DateTime(2026, 3, 9), DateTime(2026, 3, 8)),
        1,
      );
      expect(
        calendarDaysBetween(DateTime(2026, 3, 9, 23, 59), DateTime(2026, 3, 9)),
        0,
      );
      expect(
        calendarDaysBetween(
          DateTime(2026, 11, 2, 0, 30),
          DateTime(2026, 11, 1),
        ),
        1,
      );
      expect(
        calendarDaysBetween(DateTime(2027, 1, 1), DateTime(2026, 12, 25)),
        7,
      );
    });

    test('caps playback window to 10m, prefetches, renews, and skips gaps', () async {
      final day = DateTime(2026, 12, 25);
      final dayStartUs = day.toUtc().microsecondsSinceEpoch;
      final b1Start = dayStartUs + const Duration(hours: 1).inMicroseconds;
      final b1End =
          dayStartUs + const Duration(hours: 1, minutes: 25).inMicroseconds;
      final gapStart = b1End;
      final gapEnd = dayStartUs + const Duration(hours: 2).inMicroseconds;
      final b2Start = gapEnd;
      final b2End =
          dayStartUs + const Duration(hours: 2, minutes: 15).inMicroseconds;

      final playbackRequests = <Map<String, Object?>>[];
      var failRenewal = false;

      final http = _FakeHttpClient((request) async {
        if (request.method == 'GET' && request.uri.path.endsWith('/timeline')) {
          return _jsonResponse(200, {
            'data': {
              'camera_source_id': _camId,
              'from_us': dayStartUs,
              'to_us': DateTime(2026, 12, 26).toUtc().microsecondsSinceEpoch,
              'blocks': [
                {
                  'id': _blockId1,
                  'camera_source_id': _camId,
                  'timeline_start_us': b1Start,
                  'timeline_end_us': b1End,
                  'playable?': true,
                },
                {
                  'id': _blockId2,
                  'camera_source_id': _camId,
                  'timeline_start_us': b2Start,
                  'timeline_end_us': b2End,
                  'playable?': true,
                },
              ],
              'gaps': [
                {
                  'id': 'gap-1',
                  'start_us': gapStart,
                  'end_us': gapEnd,
                  'reason': 'camera_offline',
                  'open?': false,
                },
              ],
              'buckets': <Object>[],
            },
          });
        }
        if (request.method == 'POST' &&
            request.uri.path.endsWith('/playback')) {
          if (failRenewal) {
            return _jsonResponse(503, {'error': 'temporary'});
          }
          final body = Map<String, Object?>.from(
            jsonDecode(utf8.decode(request.body!)) as Map,
          );
          playbackRequests.add(body);
          final fromUs = body['from_us'] as int;
          final toUs = body['to_us'] as int;
          return _jsonResponse(201, {
            'data': {
              'playlist_path':
                  '/api/mobile/v1/media/cameras/$_camId/playlist.m3u8?media_token=t-$fromUs',
              'expires_at': '2026-12-25T19:00:00Z',
              'from_us': fromUs,
              'to_us': toUs,
            },
          });
        }
        return _jsonResponse(404, {});
      });

      final controller = CameraRecordingsController(
        api: _makeApi(http),
        cameraSourceId: _camId,
        baseUri: Uri.parse(_baseUriString),
        initialDay: day,
      );

      await controller.loadDay(day);
      expect(controller.playableBlocks.length, 2);

      // Start playback at block 1: capped to <= 10 minutes.
      final first = await controller.playFrom(
        DateTime.fromMicrosecondsSinceEpoch(b1Start, isUtc: true),
      );
      expect(first, isNotNull);
      expect(first!.duration, maxPlaybackWindowDuration);
      expect(controller.state.currentBlockIndex, 0);

      // Before 60s remaining: no prefetch.
      await controller.prefetchNextWindowIfNeeded(const Duration(minutes: 8));
      expect(playbackRequests.length, 1);

      // Within 60s of window end: prefetches next <= 10m window.
      await controller.prefetchNextWindowIfNeeded(
        const Duration(minutes: 9, seconds: 10),
      );
      expect(playbackRequests.length, 2);
      expect(controller.prefetchedWindow?.fromUs, first.toUs);

      // Silent ticket renewal does not surface an error on failure.
      failRenewal = true;
      final failedRenew = await controller.renewExpiredTicket(
        DateTime.fromMicrosecondsSinceEpoch(b1Start + 1000000, isUtc: true),
      );
      expect(failedRenew, isNull);
      expect(controller.state.error, isNull);
      failRenewal = false;

      // Seeking into a gap reports gapNotice and nextRecordedAfterGap.
      final gapSeek = await controller.playFrom(
        DateTime.fromMicrosecondsSinceEpoch(gapStart + 1000000, isUtc: true),
      );
      expect(gapSeek, isNull);
      expect(controller.state.gapNotice, 'Camera offline');
      expect(
        controller.state.nextRecordedAfterGap,
        DateTime.fromMicrosecondsSinceEpoch(b2Start, isUtc: true),
      );

      // Jump past gap and step back to previous block.
      await controller.jumpToNextRecordedAfter(
        DateTime.fromMicrosecondsSinceEpoch(gapStart, isUtc: true),
      );
      expect(controller.state.currentBlockIndex, 1);
      await controller.stepPreviousBlock();
      expect(controller.state.currentBlockIndex, 0);
      await controller.stepNextBlock();
      expect(controller.state.currentBlockIndex, 1);

      controller.dispose();
    });

    test(
      'loadDay drops the previous day\'s blocks when the new day fails',
      () async {
        final today = DateTime(2026, 12, 25);
        final yesterday = DateTime(2026, 12, 24);
        final todayStartUs = today.toUtc().microsecondsSinceEpoch;
        var failToday = false;
        final http = _FakeHttpClient((request) async {
          final fromUs = int.parse(
            request.uri.queryParameters['from_us'] ?? '0',
          );
          if (fromUs != todayStartUs || failToday) {
            return _jsonResponse(503, {'error': 'temporary'});
          }
          return _jsonResponse(200, {
            'data': {
              'camera_source_id': _camId,
              'from_us': todayStartUs,
              'to_us': DateTime(2026, 12, 26).toUtc().microsecondsSinceEpoch,
              'blocks': [
                {
                  'id': _blockId1,
                  'camera_source_id': _camId,
                  'timeline_start_us':
                      todayStartUs + const Duration(hours: 1).inMicroseconds,
                  'timeline_end_us':
                      todayStartUs + const Duration(hours: 2).inMicroseconds,
                  'playable?': true,
                },
              ],
              'gaps': <Object>[],
              'buckets': <Object>[],
            },
          });
        });
        final controller = CameraRecordingsController(
          api: _makeApi(http),
          cameraSourceId: _camId,
          baseUri: Uri.parse(_baseUriString),
          initialDay: today,
        );

        await controller.loadDay(today);
        expect(controller.playableBlocks, hasLength(1));

        // Same-day refresh failure preserves stale coverage while reporting error.
        failToday = true;
        await controller.loadDay(today);
        expect(controller.playableBlocks, hasLength(1));
        expect(controller.state.error, isNotNull);

        // Switching to a different day clears coverage immediately on failure.
        failToday = false;
        await controller.loadDay(yesterday);
        expect(controller.state.selectedDay, yesterday);
        expect(controller.state.coverage, isNull);
        expect(controller.playableBlocks, isEmpty);
        expect(controller.state.error, isNotNull);
        controller.dispose();
      },
    );

    test('playFrom clears activeWindow and prefetch on 403 and generic errors', () async {
      final day = DateTime(2026, 12, 25);
      final dayStartUs = day.toUtc().microsecondsSinceEpoch;
      final b1Start = dayStartUs + const Duration(hours: 1).inMicroseconds;
      final b1End = dayStartUs + const Duration(hours: 2).inMicroseconds;
      final b2Start = dayStartUs + const Duration(hours: 3).inMicroseconds;
      final b2End = dayStartUs + const Duration(hours: 4).inMicroseconds;
      var playbackMode = 'ok';

      final http = _FakeHttpClient((request) async {
        if (request.method == 'GET' && request.uri.path.endsWith('/timeline')) {
          return _jsonResponse(200, {
            'data': {
              'camera_source_id': _camId,
              'from_us': dayStartUs,
              'to_us': DateTime(2026, 12, 26).toUtc().microsecondsSinceEpoch,
              'blocks': [
                {
                  'id': _blockId1,
                  'camera_source_id': _camId,
                  'timeline_start_us': b1Start,
                  'timeline_end_us': b1End,
                  'playable?': true,
                },
                {
                  'id': _blockId2,
                  'camera_source_id': _camId,
                  'timeline_start_us': b2Start,
                  'timeline_end_us': b2End,
                  'playable?': true,
                },
              ],
              'gaps': <Object>[],
              'buckets': <Object>[],
            },
          });
        }
        if (request.method == 'POST' &&
            request.uri.path.endsWith('/playback')) {
          if (playbackMode == '403') {
            return _jsonResponse(403, {'error': 'forbidden'});
          }
          if (playbackMode == 'throw') {
            throw StateError('synthetic transport failure');
          }
          final body = Map<String, Object?>.from(
            jsonDecode(utf8.decode(request.body!)) as Map,
          );
          final fromUs = body['from_us'] as int;
          return _jsonResponse(201, {
            'data': {
              'playlist_path':
                  '/api/mobile/v1/media/cameras/$_camId/playlist.m3u8?media_token=t-$fromUs',
              'expires_at': '2026-12-25T19:00:00Z',
              'from_us': fromUs,
              'to_us': body['to_us'] as int,
            },
          });
        }
        return _jsonResponse(404, {});
      });

      final controller = CameraRecordingsController(
        api: _makeApi(http),
        cameraSourceId: _camId,
        baseUri: Uri.parse(_baseUriString),
        initialDay: day,
      );
      await controller.loadDay(day);

      // 403 replacement clears activeWindow, playlistUri, and prefetch.
      expect(
        await controller.playFrom(
          DateTime.fromMicrosecondsSinceEpoch(b1Start, isUtc: true),
        ),
        isNotNull,
      );
      await controller.prefetchNextWindowIfNeeded(
        const Duration(minutes: 9, seconds: 30),
      );
      expect(controller.prefetchedWindow, isNotNull);

      playbackMode = '403';
      expect(
        await controller.playFrom(
          DateTime.fromMicrosecondsSinceEpoch(b2Start, isUtc: true),
        ),
        isNull,
      );
      expect(controller.state.activeWindow, isNull);
      expect(controller.state.playlistUri, isNull);
      expect(controller.state.currentBlockIndex, isNull);
      expect(controller.state.isPlaying, isFalse);
      expect(controller.state.permissionDenied, isTrue);
      expect(controller.prefetchedWindow, isNull);
      expect(controller.activatePrefetchedWindow(), isFalse);

      // Generic exception replacement also clears everything.
      playbackMode = 'ok';
      await controller.loadDay(day);
      expect(
        await controller.playFrom(
          DateTime.fromMicrosecondsSinceEpoch(b1Start, isUtc: true),
        ),
        isNotNull,
      );
      await controller.prefetchNextWindowIfNeeded(
        const Duration(minutes: 9, seconds: 30),
      );
      expect(controller.prefetchedWindow, isNotNull);

      playbackMode = 'throw';
      expect(
        await controller.playFrom(
          DateTime.fromMicrosecondsSinceEpoch(b2Start, isUtc: true),
        ),
        isNull,
      );
      expect(controller.state.activeWindow, isNull);
      expect(controller.state.playlistUri, isNull);
      expect(controller.state.currentBlockIndex, isNull);
      expect(controller.state.isPlaying, isFalse);
      expect(controller.state.error, isNotNull);
      expect(controller.prefetchedWindow, isNull);
      expect(controller.activatePrefetchedWindow(), isFalse);
      controller.dispose();
    });

    test('advancing playback across contiguous blocks updates currentBlockIndex, next/prev, and survives renewal', () async {
      final day = DateTime(2026, 12, 25);
      final dayStartUs = day.toUtc().microsecondsSinceEpoch;
      final minuteUs = const Duration(minutes: 1).inMicroseconds;
      final baseStart = dayStartUs + const Duration(hours: 1).inMicroseconds;
      final blocks = [
        for (var i = 0; i < 10; i++)
          {
            'id': 'blk-$i',
            'camera_source_id': _camId,
            'timeline_start_us': baseStart + i * minuteUs,
            'timeline_end_us': baseStart + (i + 1) * minuteUs,
            'playable?': true,
          },
      ];

      final http = _FakeHttpClient((request) async {
        if (request.method == 'GET' && request.uri.path.endsWith('/timeline')) {
          return _jsonResponse(200, {
            'data': {
              'camera_source_id': _camId,
              'from_us': dayStartUs,
              'to_us': DateTime(2026, 12, 26).toUtc().microsecondsSinceEpoch,
              'blocks': blocks,
              'gaps': <Object>[],
              'buckets': <Object>[],
            },
          });
        }
        if (request.method == 'POST' &&
            request.uri.path.endsWith('/playback')) {
          final body = Map<String, Object?>.from(
            jsonDecode(utf8.decode(request.body!)) as Map,
          );
          final fromUs = body['from_us'] as int;
          return _jsonResponse(201, {
            'data': {
              'playlist_path':
                  '/api/mobile/v1/media/cameras/$_camId/playlist.m3u8?media_token=t-$fromUs',
              'expires_at': '2026-12-25T19:00:00Z',
              'from_us': fromUs,
              'to_us': body['to_us'] as int,
            },
          });
        }
        return _jsonResponse(404, {});
      });

      final controller = CameraRecordingsController(
        api: _makeApi(http),
        cameraSourceId: _camId,
        baseUri: Uri.parse(_baseUriString),
        initialDay: day,
      );
      await controller.loadDay(day);

      var notifications = 0;
      controller.addListener(() => notifications++);

      await controller.playFrom(
        DateTime.fromMicrosecondsSinceEpoch(baseStart, isUtc: true),
      );
      expect(controller.state.currentBlockIndex, 0);

      final notificationsBefore = notifications;
      await controller.prefetchNextWindowIfNeeded(
        const Duration(minutes: 3, seconds: 10),
      );
      expect(controller.state.currentBlockIndex, 3);
      expect(notifications, greaterThan(notificationsBefore));

      // Next advances from block 3 -> block 4, not back to block 1.
      final next = await controller.stepNextBlock();
      expect(next?.fromUs, baseStart + 4 * minuteUs);
      expect(controller.state.currentBlockIndex, 4);

      final prev = await controller.stepPreviousBlock();
      expect(prev?.fromUs, baseStart + 3 * minuteUs);
      expect(controller.state.currentBlockIndex, 3);

      // Renew ticket at block 5 + 15s and advance into block 6.
      final renewAt = DateTime.fromMicrosecondsSinceEpoch(
        baseStart + 5 * minuteUs + const Duration(seconds: 15).inMicroseconds,
        isUtc: true,
      );
      final renewed = await controller.renewExpiredTicket(renewAt);
      expect(renewed, isNotNull);
      expect(controller.state.currentBlockIndex, 5);
      expect(controller.state.currentPosition, Duration.zero);

      await controller.prefetchNextWindowIfNeeded(const Duration(minutes: 1));
      expect(controller.state.currentBlockIndex, 6);
      final afterRenewNext = await controller.stepNextBlock();
      expect(afterRenewNext?.fromUs, baseStart + 7 * minuteUs);
      expect(controller.state.currentBlockIndex, 7);

      controller.dispose();
    });

    test('next and previous resolve across a gap inside an active playback window', () async {
      final day = DateTime(2026, 12, 25);
      final dayStartUs = day.toUtc().microsecondsSinceEpoch;
      final minuteUs = const Duration(minutes: 1).inMicroseconds;
      final baseStart = dayStartUs + const Duration(hours: 1).inMicroseconds;
      final http = _FakeHttpClient((request) async {
        if (request.method == 'GET' && request.uri.path.endsWith('/timeline')) {
          return _jsonResponse(200, {
            'data': {
              'camera_source_id': _camId,
              'from_us': dayStartUs,
              'to_us': DateTime(2026, 12, 26).toUtc().microsecondsSinceEpoch,
              'blocks': [
                {
                  'id': _blockId1,
                  'camera_source_id': _camId,
                  'timeline_start_us': baseStart,
                  'timeline_end_us': baseStart + minuteUs,
                  'playable?': true,
                },
                {
                  'id': _blockId2,
                  'camera_source_id': _camId,
                  'timeline_start_us': baseStart + 2 * minuteUs,
                  'timeline_end_us': baseStart + 3 * minuteUs,
                  'playable?': true,
                },
              ],
              'gaps': <Object>[],
              'buckets': <Object>[],
            },
          });
        }
        if (request.method == 'POST' &&
            request.uri.path.endsWith('/playback')) {
          final body = Map<String, Object?>.from(
            jsonDecode(utf8.decode(request.body!)) as Map,
          );
          final fromUs = body['from_us'] as int;
          return _jsonResponse(201, {
            'data': {
              'playlist_path':
                  '/api/mobile/v1/media/cameras/$_camId/playlist.m3u8?media_token=t-$fromUs',
              'expires_at': '2026-12-25T19:00:00Z',
              'from_us': fromUs,
              'to_us': body['to_us'] as int,
            },
          });
        }
        return _jsonResponse(404, {});
      });

      final controller = CameraRecordingsController(
        api: _makeApi(http),
        cameraSourceId: _camId,
        baseUri: Uri.parse(_baseUriString),
        initialDay: day,
      );
      await controller.loadDay(day);
      await controller.playFrom(
        DateTime.fromMicrosecondsSinceEpoch(baseStart, isUtc: true),
      );
      await controller.prefetchNextWindowIfNeeded(
        const Duration(minutes: 1, seconds: 30),
      );
      expect(controller.state.currentBlockIndex, isNull);

      final next = await controller.stepNextBlock();
      expect(next?.fromUs, baseStart + 2 * minuteUs);

      await controller.playFrom(
        DateTime.fromMicrosecondsSinceEpoch(baseStart, isUtc: true),
      );
      await controller.prefetchNextWindowIfNeeded(
        const Duration(minutes: 1, seconds: 30),
      );
      final prev = await controller.stepPreviousBlock();
      expect(prev?.fromUs, baseStart);
      controller.dispose();
    });

    test('a late prefetch started before ticket renewal cannot publish or activate', () async {
      final day = DateTime(2026, 12, 25);
      final dayStartUs = day.toUtc().microsecondsSinceEpoch;
      final b1Start = dayStartUs + const Duration(hours: 1).inMicroseconds;
      final b1End = dayStartUs + const Duration(hours: 2).inMicroseconds;
      final gate = Completer<void>();
      var playbackCalls = 0;

      final http = _FakeHttpClient((request) async {
        if (request.method == 'GET' && request.uri.path.endsWith('/timeline')) {
          return _jsonResponse(200, {
            'data': {
              'camera_source_id': _camId,
              'from_us': dayStartUs,
              'to_us': DateTime(2026, 12, 26).toUtc().microsecondsSinceEpoch,
              'blocks': [
                {
                  'id': _blockId1,
                  'camera_source_id': _camId,
                  'timeline_start_us': b1Start,
                  'timeline_end_us': b1End,
                  'playable?': true,
                },
              ],
              'gaps': <Object>[],
              'buckets': <Object>[],
            },
          });
        }
        if (request.method == 'POST' &&
            request.uri.path.endsWith('/playback')) {
          final call = ++playbackCalls;
          final body = Map<String, Object?>.from(
            jsonDecode(utf8.decode(request.body!)) as Map,
          );
          final fromUs = body['from_us'] as int;
          if (call == 2) {
            await gate.future;
          }
          return _jsonResponse(201, {
            'data': {
              'playlist_path':
                  '/api/mobile/v1/media/cameras/$_camId/playlist.m3u8?media_token=t-$call-$fromUs',
              'expires_at': '2026-12-25T19:00:00Z',
              'from_us': fromUs,
              'to_us': body['to_us'] as int,
            },
          });
        }
        return _jsonResponse(404, {});
      });

      final controller = CameraRecordingsController(
        api: _makeApi(http),
        cameraSourceId: _camId,
        baseUri: Uri.parse(_baseUriString),
        initialDay: day,
      );
      await controller.loadDay(day);
      await controller.playFrom(
        DateTime.fromMicrosecondsSinceEpoch(b1Start, isUtc: true),
      );
      final prefetch = controller.prefetchNextWindowIfNeeded(
        const Duration(minutes: 9, seconds: 30),
      );
      await Future<void>.delayed(Duration.zero);

      final renewed = await controller.renewExpiredTicket(
        DateTime.fromMicrosecondsSinceEpoch(
          b1Start + const Duration(minutes: 5).inMicroseconds,
          isUtc: true,
        ),
      );
      expect(renewed, isNotNull);

      gate.complete();
      await prefetch;

      expect(controller.prefetchedWindow, isNull);
      expect(controller.activatePrefetchedWindow(), isFalse);
      expect(controller.state.activeWindow, same(renewed));
      controller.dispose();
    });

    test('loadDay sets permissionDenied on HTTP 403', () async {
      final http = _FakeHttpClient(
        (_) async => _jsonResponse(403, {'error': 'forbidden'}),
      );
      final controller = CameraRecordingsController(
        api: _makeApi(http),
        cameraSourceId: _camId,
        baseUri: Uri.parse(_baseUriString),
      );

      await controller.loadDay(DateTime(2026, 12, 25));
      expect(controller.state.permissionDenied, isTrue);
      expect(controller.state.coverage, isNull);
      controller.dispose();
    });
  });

  group('PTZ & stream quality', () {
    test('parses CameraPtzCapabilities, CameraSource.supportsPtz, and CameraStreamProfile.displayLabel', () {
      final caps = CameraPtzCapabilities.fromJson({
        'pan_tilt': true,
        'zoom': false,
        'presets': true,
      });
      expect(caps.panTilt, isTrue);
      expect(caps.zoom, isFalse);
      expect(caps.presets, isTrue);
      expect(caps.isSupported, isTrue);

      expect(CameraPtzCapabilities.fromJson(null).isSupported, isFalse);
      expect(
        CameraPtzCapabilities.fromJson({
          'pan_tilt': false,
          'zoom': false,
          'presets': false,
        }).isSupported,
        isFalse,
      );

      final ptzCam = CameraSource.fromJson({
        'id': _camId,
        'display_name': 'Courtyard PTZ',
        'ptz_capabilities': {'pan_tilt': true, 'zoom': true, 'presets': false},
      });
      expect(ptzCam.supportsPtz, isTrue);

      final legacyPtzCam = CameraSource.fromJson({
        'id': _camId,
        'display_name': 'Gate PTZ',
        'ptz': {'pan_tilt': false, 'zoom': true, 'presets': false},
      });
      expect(legacyPtzCam.supportsPtz, isTrue);

      final fixedCam = CameraSource.fromJson({
        'id': _camId,
        'display_name': 'Lobby fixed',
      });
      expect(fixedCam.supportsPtz, isFalse);

      const highProfile = CameraStreamProfile(
        id: 'p-high',
        profileName: 'main_1080',
        codecHint: 'h264',
      );
      const medProfile = CameraStreamProfile(
        id: 'p-med',
        profileName: 'mid_720',
        codecHint: 'h264',
      );
      const lowProfile = CameraStreamProfile(
        id: 'p-low',
        profileName: 'sub',
        codecHint: 'h264',
      );
      const customProfile = CameraStreamProfile(
        id: 'p-custom',
        profileName: 'night_view',
        codecHint: 'hevc',
      );
      expect(highProfile.displayLabel, 'High · main_1080');
      expect(highProfile.shortQualityLabel, 'High');
      expect(medProfile.displayLabel, 'Medium · mid_720');
      expect(medProfile.shortQualityLabel, 'Medium');
      expect(lowProfile.displayLabel, 'Low · sub');
      expect(lowProfile.shortQualityLabel, 'Low');
      expect(customProfile.displayLabel, 'Night view · HEVC');
      expect(customProfile.shortQualityLabel, 'Night view');
    });

    test('CameraLiveController sends stream_profile_id without tile when preferredProfileId is set', () async {
      final openBodies = <Map<String, Object?>>[];
      final http = _FakeHttpClient((request) async {
        final path = request.uri.path;
        if (request.method == 'POST' && path == '/api/camera-relay-sessions') {
          openBodies.add(
            Map<String, Object?>.from(
              jsonDecode(utf8.decode(request.body!)) as Map,
            ),
          );
          return _jsonResponse(201, {
            'data': {
              'id': _relayId,
              'camera_source_id': _camId,
              'status': 'active',
              'playback_state': 'ready',
              'webrtc_enabled': false,
            },
          });
        }
        if (request.method == 'POST' && path.endsWith('/close')) {
          return _jsonResponse(200, {'data': {}});
        }
        return _jsonResponse(200, {'data': {}});
      });

      final controller = CameraLiveController(
        api: _makeApi(http),
        cameraSourceId: _camId,
        peerFactory: _FakePeerFactory(),
        registry: CameraLiveSessionRegistry(),
      );

      await controller.start(
        tileWidth: 1280,
        tileHeight: 720,
        preferredProfileId: 'prof-low',
      );
      expect(openBodies.single, {
        'camera_source_id': _camId,
        'stream_profile_id': 'prof-low',
        'include_webrtc_offer': true,
      });
      expect(openBodies.single.containsKey('tile'), isFalse);

      await controller.retry();
      expect(openBodies.last, {
        'camera_source_id': _camId,
        'stream_profile_id': 'prof-low',
        'include_webrtc_offer': true,
      });
      controller.dispose();
    });

    test('CameraPtzController sends press-and-hold heartbeats, stops, goes to preset, and releases on dispose', () async {
      final calls = <String>[];
      final holdIds = <String>[];
      final http = _FakeHttpClient((request) async {
        calls.add('${request.method} ${request.uri.path}');
        if (request.method == 'GET' && request.uri.path.endsWith('/ptz')) {
          return _jsonResponse(200, {
            'data': {
              'capabilities': {'pan_tilt': true, 'zoom': true, 'presets': true},
              'presets': [
                {'id': 'home', 'name': 'Gate home'},
                {'id': 'dock', 'name': 'Loading dock'},
              ],
              'controller_name': 'Alex Operator',
              'is_controlled_by_me': false,
              'supported': true,
            },
          });
        }
        if (request.body != null && request.body!.isNotEmpty) {
          final body = jsonDecode(utf8.decode(request.body!)) as Map;
          final holdId = body['hold_id'];
          if (holdId is String) holdIds.add(holdId);
        }
        return _jsonResponse(200, {
          'data': {'ok': true},
        });
      });

      final ptz = CameraPtzController(
        api: _makeApi(http),
        cameraSourceId: _camId,
        holdInterval: const Duration(milliseconds: 20),
      );

      await ptz.prepare();
      expect(ptz.prepared, isTrue);
      expect(ptz.routeMissing, isFalse);
      expect(ptz.presets.map((p) => p.name).toList(), [
        'Gate home',
        'Loading dock',
      ]);
      expect(ptz.controllerName, 'Alex Operator');

      await ptz.startMove(pan: 1);
      expect(ptz.moving, isTrue);
      expect(ptz.activeDirection, 'right');

      await Future<void>.delayed(const Duration(milliseconds: 65));
      await ptz.stopMove();
      expect(ptz.moving, isFalse);
      expect(calls.where((c) => c.endsWith('/ptz/move')).length, 1);
      expect(
        calls.where((c) => c.endsWith('/ptz/hold')).length,
        greaterThanOrEqualTo(1),
      );
      expect(holdIds.toSet().length, 1);
      expect(calls.where((c) => c.endsWith('/ptz/stop')).length, 1);

      final holdsAfterStop = calls.where((c) => c.endsWith('/ptz/hold')).length;
      await Future<void>.delayed(const Duration(milliseconds: 45));
      expect(
        calls.where((c) => c.endsWith('/ptz/hold')).length,
        holdsAfterStop,
      );

      await ptz.goToPreset('home');
      expect(calls.where((c) => c.endsWith('/ptz/preset')).length, 1);

      ptz.dispose();
      await Future<void>.delayed(Duration.zero);
      expect(calls.where((c) => c.endsWith('/ptz/release')).length, 1);
    });

    test(
      'CameraPtzController marks routeMissing cleanly on HTTP 404',
      () async {
        final http = _FakeHttpClient(
          (_) async => _jsonResponse(404, {
            'errors': {'detail': 'Not Found'},
          }),
        );
        final ptz = CameraPtzController(
          api: _makeApi(http),
          cameraSourceId: _camId,
        );

        await ptz.prepare();
        expect(ptz.routeMissing, isTrue);
        expect(
          ptz.notice,
          'PTZ control from the phone needs a ServiceRadar server update.',
        );
        expect(http.requests, hasLength(1));

        // Subsequent prepare or move calls do not spam the missing route.
        await ptz.prepare();
        await ptz.startMove(tilt: 1);
        expect(http.requests, hasLength(1));
        ptz.dispose();
      },
    );

    test(
      'CameraPtzController sends stop only after an in-flight move settles',
      () async {
        final calls = <String>[];
        final moveResponse = Completer<MobileHttpResponse>();
        final http = _FakeHttpClient((request) {
          calls.add(request.uri.path.split('/').last);
          if (request.uri.path.endsWith('/ptz/move')) {
            return moveResponse.future;
          }
          return Future.value(
            _jsonResponse(200, {
              'data': {'ok': true},
            }),
          );
        });
        final ptz = CameraPtzController(
          api: _makeApi(http),
          cameraSourceId: _camId,
          initialCapabilities: const CameraPtzCapabilities(
            panTilt: true,
            zoom: true,
          ),
        );

        final move = ptz.startMove(pan: 1);
        await Future<void>.delayed(Duration.zero);
        final stop = ptz.stopMove();
        await Future<void>.delayed(Duration.zero);
        expect(calls, ['move']);

        moveResponse.complete(
          _jsonResponse(200, {
            'data': {'ok': true},
          }),
        );
        await move;
        await stop;
        expect(calls, ['move', 'stop']);
        expect(ptz.isControlledByMe, isTrue);
        ptz.dispose();
      },
    );

    test('CameraPtzController releases control won by a preset still in flight at dispose', () async {
      final calls = <String>[];
      final presetResponse = Completer<MobileHttpResponse>();
      final http = _FakeHttpClient((request) {
        calls.add(request.uri.path.split('/').last);
        if (request.uri.path.endsWith('/ptz/preset')) {
          return presetResponse.future;
        }
        return Future.value(
          _jsonResponse(200, {
            'data': {'ok': true},
          }),
        );
      });
      final ptz = CameraPtzController(
        api: _makeApi(http),
        cameraSourceId: _camId,
      );

      unawaited(ptz.goToPreset('home'));
      await Future<void>.delayed(Duration.zero);
      expect(calls, ['preset']);

      ptz.dispose();
      await Future<void>.delayed(Duration.zero);
      expect(calls, ['preset']);

      presetResponse.complete(
        _jsonResponse(200, {
          'data': {'ok': true},
        }),
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(calls, ['preset', 'release']);
    });

    test('CameraPtzController releases after a stopped move settles and skips release when it fails', () async {
      Future<List<String>> run({required bool moveSucceeds}) async {
        final calls = <String>[];
        final moveResponse = Completer<MobileHttpResponse>();
        final http = _FakeHttpClient((request) {
          calls.add(request.uri.path.split('/').last);
          if (request.uri.path.endsWith('/ptz/move')) {
            return moveResponse.future;
          }
          return Future.value(
            _jsonResponse(200, {
              'data': {'ok': true},
            }),
          );
        });
        final ptz = CameraPtzController(
          api: _makeApi(http),
          cameraSourceId: _camId,
          initialCapabilities: const CameraPtzCapabilities(panTilt: true),
        );

        final move = ptz.startMove(pan: 1);
        await Future<void>.delayed(Duration.zero);
        final stop = ptz.stopMove();
        final release = ptz.release();
        await Future<void>.delayed(Duration.zero);
        expect(calls, ['move']);

        moveResponse.complete(
          moveSucceeds
              ? _jsonResponse(200, {
                  'data': {'ok': true},
                })
              : _jsonResponse(409, {'error': 'ptz_controlled_by_other'}),
        );
        await move;
        await stop;
        await release;
        expect(ptz.isControlledByMe, isFalse);
        ptz.dispose();
        await Future<void>.delayed(Duration.zero);
        return calls;
      }

      expect(await run(moveSucceeds: true), ['move', 'stop', 'release']);
      expect(await run(moveSucceeds: false), ['move', 'stop']);
    });

    test(
      'CameraPtzController keeps PTZ usable after a missing preset',
      () async {
        final http = _FakeHttpClient((request) async {
          if (request.uri.path.endsWith('/ptz/preset')) {
            return _jsonResponse(404, {
              'error': 'preset_not_found',
              'message': 'PTZ preset not found.',
            });
          }
          if (request.method == 'GET') {
            return _jsonResponse(200, {
              'data': {
                'supported': true,
                'capabilities': {
                  'pan_tilt': true,
                  'zoom': false,
                  'presets': true,
                },
                'presets': [
                  {'id': 'gone', 'name': 'Old view'},
                  {'id': 'home', 'name': 'Home view'},
                ],
                'controller_name': null,
                'is_controlled_by_me': false,
              },
            });
          }
          return _jsonResponse(200, {
            'data': {'ok': true},
          });
        });
        final ptz = CameraPtzController(
          api: _makeApi(http),
          cameraSourceId: _camId,
        );

        await ptz.prepare();
        await ptz.goToPreset('gone');
        expect(ptz.routeMissing, isFalse);
        expect(ptz.isControlledByMe, isFalse);
        expect(ptz.notice, 'This PTZ preset no longer exists.');
        expect(ptz.presets.map((p) => p.id), ['home']);

        await ptz.startMove(pan: 1);
        expect(
          http.requests.map((r) => r.uri.path.split('/').last),
          contains('move'),
        );
        await ptz.stopMove();
        ptz.dispose();
      },
    );

    test('CameraPtzController does not claim control after another operator rejects a move', () async {
      final http = _FakeHttpClient(
        (_) async => _jsonResponse(409, {
          'error': 'ptz_controlled_by_other',
          'controller_name': 'Blake Operator',
        }),
      );
      final ptz = CameraPtzController(
        api: _makeApi(http),
        cameraSourceId: _camId,
        initialCapabilities: const CameraPtzCapabilities(panTilt: true),
      );

      await ptz.startMove(tilt: 1);
      expect(ptz.isControlledByMe, isFalse);
      expect(ptz.moving, isFalse);
      expect(ptz.notice, 'Another operator is controlling this camera.');
      ptz.dispose();
    });

    test('CameraPtzController silent probe handles 404, ptz_unsupported, false, and true status', () async {
      // 404 during silent probe: marks routeMissing with no error notice.
      final missingHttp = _FakeHttpClient(
        (_) async => _jsonResponse(404, {
          'errors': {'detail': 'Not Found'},
        }),
      );
      final missingPtz = CameraPtzController(
        api: _makeApi(missingHttp),
        cameraSourceId: _camId,
      );
      await missingPtz.prepare(silent: true);
      expect(missingPtz.routeMissing, isTrue);
      expect(missingPtz.isSupported, isFalse);
      expect(missingPtz.notice, isNull);
      missingPtz.dispose();

      // ptz_unsupported during silent probe: marks unsupported with no notice.
      final unsupportedHttp = _FakeHttpClient(
        (_) async => _jsonResponse(400, {'error': 'ptz_unsupported'}),
      );
      final unsupportedPtz = CameraPtzController(
        api: _makeApi(unsupportedHttp),
        cameraSourceId: _camId,
      );
      await unsupportedPtz.prepare(silent: true);
      expect(unsupportedPtz.unsupported, isTrue);
      expect(unsupportedPtz.isSupported, isFalse);
      expect(unsupportedPtz.notice, isNull);
      unsupportedPtz.dispose();

      // 200 OK with supported: false and empty capabilities/presets.
      final falseHttp = _FakeHttpClient(
        (_) async => _jsonResponse(200, {
          'data': {
            'supported': false,
            'capabilities': {
              'pan_tilt': false,
              'zoom': false,
              'presets': false,
            },
            'presets': <Object>[],
          },
        }),
      );
      final falsePtz = CameraPtzController(
        api: _makeApi(falseHttp),
        cameraSourceId: _camId,
      );
      await falsePtz.prepare(silent: true);
      expect(falsePtz.status?.supported, isFalse);
      expect(falsePtz.unsupported, isTrue);
      expect(falsePtz.isSupported, isFalse);
      expect(falsePtz.hasControlSurface, isFalse);
      expect(falsePtz.notice, isNull);
      falsePtz.dispose();

      // 200 OK with supported: true exposes isSupported cleanly.
      final trueHttp = _FakeHttpClient(
        (_) async => _jsonResponse(200, {
          'data': {
            'supported': true,
            'capabilities': {'pan_tilt': true, 'zoom': true, 'presets': false},
            'presets': <Object>[],
          },
        }),
      );
      final truePtz = CameraPtzController(
        api: _makeApi(trueHttp),
        cameraSourceId: _camId,
      );
      await truePtz.prepare(silent: true);
      expect(truePtz.status?.supported, isTrue);
      expect(truePtz.unsupported, isFalse);
      expect(truePtz.isSupported, isTrue);
      expect(truePtz.hasControlSurface, isTrue);
      expect(truePtz.notice, isNull);
      truePtz.dispose();
    });

    test('alignH264AnswerFmtp aligns iOS H.264 fmtp to offer for ExWebRTC strict matching', () {
      const offer =
          'v=0\r\n'
          'm=video 9 UDP/TLS/RTP/SAVPF 96\r\n'
          'a=rtpmap:96 H264/90000\r\n'
          'a=fmtp:96 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f\r\n'
          'm=audio 9 UDP/TLS/RTP/SAVPF 111\r\n'
          'a=rtpmap:111 opus/48000/2\r\n'
          'a=fmtp:111 minptime=10;useinbandfec=1\r\n';
      const iosAnswer =
          'v=0\r\n'
          'm=video 9 UDP/TLS/RTP/SAVPF 96\r\n'
          'a=rtpmap:96 H264/90000\r\n'
          'a=fmtp:96 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e034;sps-pps-idr-in-keyframe=1\r\n'
          'm=audio 9 UDP/TLS/RTP/SAVPF 111\r\n'
          'a=rtpmap:111 opus/48000/2\r\n'
          'a=fmtp:111 minptime=10;useinbandfec=1\r\n';

      final aligned = alignH264AnswerFmtp(offer, iosAnswer);
      expect(
        aligned,
        contains(
          'a=fmtp:96 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f\r\n',
        ),
      );
      expect(aligned, isNot(contains('42e034')));
      expect(aligned, isNot(contains('sps-pps-idr-in-keyframe')));
      // Non-H.264 fmtp lines remain untouched.
      expect(aligned, contains('a=fmtp:111 minptime=10;useinbandfec=1\r\n'));
    });
  });

  group('Large-fleet camera scale & starring', () {
    test('InstallationStore persists starred cameras per installation and wipes on sign-out', () async {
      final store = InstallationStore(InMemoryKeyValueStore());
      const instA = '00000000-0000-4000-8000-00000000a001';
      const instB = '00000000-0000-4000-8000-00000000b001';
      const camA = '00000000-0000-4000-8000-000000001001';
      const camB = '00000000-0000-4000-8000-000000001002';

      expect(await store.loadStarredCameraIds(instA), isEmpty);

      final afterSave = await store.saveStarredCameraIds(instA, {camA, camB});
      expect(afterSave, {camA, camB});
      expect(await store.loadStarredCameraIds(instA), {camA, camB});
      expect(await store.loadStarredCameraIds(instB), isEmpty);

      final afterToggleOff = await store.toggleStarredCameraId(instA, camA);
      expect(afterToggleOff, {camB});

      final afterToggleOn = await store.toggleStarredCameraId(instB, camA);
      expect(afterToggleOn, {camA});

      await store.wipeForSignOut(instA);
      expect(await store.loadStarredCameraIds(instA), isEmpty);
      expect(await store.loadStarredCameraIds(instB), {camA});
    });

    test('CameraGroupSummary sorts 8,000-camera stats worst-first and handles null keys', () {
      final groups = CameraGroupSummary.fromStatsRows(CameraGroupBy.region, [
        {
          'region': 'Region North',
          'availability_status': 'available',
          'cameras': 4000,
        },
        {
          'region': 'Region East',
          'availability_status': 'available',
          'cameras': 2880,
        },
        {
          'region': 'Region East',
          'availability_status': 'unavailable',
          'cameras': 120,
        },
        {'region': null, 'availability_status': 'available', 'cameras': 1000},
      ]);

      expect(groups.length, 3);
      expect(groups[0].label, 'Region East');
      expect(groups[0].offlineCount, 120);
      expect(groups[0].onlineCount, 2880);
      expect(groups[0].totalCount, 3000);
      expect(groups[0].fraction, closeTo(3000 / 4000, 0.0001));

      expect(groups[1].label, 'Region North');
      expect(groups[1].offlineCount, 0);
      expect(groups[1].totalCount, 4000);
      expect(groups[1].fraction, 1.0);

      expect(groups[2].label, 'No region');
      expect(groups[2].rawKey, isNull);
      expect(groups[2].totalCount, 1000);
    });

    test('CameraApi.loadCameraFleetSummary aggregates 8,000 cameras and populates SWR cache', () async {
      final queries = <String>[];
      final fixedNow = DateTime.utc(2026, 6, 15, 14, 30, 0);
      final http = _FakeHttpClient((request) async {
        final body = jsonDecode(utf8.decode(request.body!)) as Map;
        final query = body['query'] as String;
        queries.add(query);
        if (query.contains('by availability_status')) {
          return _jsonResponse(200, {
            'results': [
              {'availability_status': 'available', 'cameras': 7880},
              {'availability_status': 'unavailable', 'cameras': 120},
            ],
          });
        }
        if (query.contains('by region,availability_status')) {
          return _jsonResponse(200, {
            'results': [
              {
                'region': 'Region East',
                'availability_status': 'unavailable',
                'cameras': 80,
              },
              {
                'region': 'Region East',
                'availability_status': 'available',
                'cameras': 3920,
              },
              {
                'region': 'Region West',
                'availability_status': 'unavailable',
                'cameras': 40,
              },
              {
                'region': 'Region West',
                'availability_status': 'available',
                'cameras': 3960,
              },
            ],
          });
        }
        if (query.contains('by vendor,availability_status')) {
          return _jsonResponse(200, {
            'results': [
              {
                'vendor': 'Acme Optics',
                'availability_status': 'available',
                'cameras': 8000,
              },
            ],
          });
        }
        if (query.contains('by model,availability_status')) {
          return _jsonResponse(200, {
            'results': [
              {
                'model': 'Dome-X4',
                'availability_status': 'available',
                'cameras': 8000,
              },
            ],
          });
        }
        if (query.contains('last_event_type:"motion"')) {
          return _jsonResponse(200, {
            'results': List.generate(
              15,
              (i) => {
                'id':
                    '00000000-0000-4000-8000-${(i + 1).toString().padLeft(12, '0')}',
                'display_name': 'Gate ${i + 1}',
                'availability_status': 'available',
                'last_event_type': 'motion',
                'last_event_at': fixedNow
                    .subtract(Duration(minutes: i + 1))
                    .toIso8601String(),
              },
            ),
          });
        }
        return _jsonResponse(200, {'results': <Object>[]});
      });

      final api = _makeApi(http, now: () => fixedNow);
      final fleet = await api.loadCameraFleetSummary();

      expect(fleet.totalCount, 8000);
      expect(fleet.onlineCount, 7880);
      expect(fleet.offlineCount, 120);
      expect(fleet.isSmallFleet, isFalse);
      expect(fleet.primaryHeadline, '120 offline');
      expect(fleet.subtitle, '7,880 of 8,000 online');
      expect(fleet.groups[CameraGroupBy.region]!.first.label, 'Region East');
      expect(fleet.groups[CameraGroupBy.vendor]!.single.label, 'Acme Optics');
      expect(fleet.groups[CameraGroupBy.model]!.single.label, 'Dome-X4');
      expect(fleet.recentMotion.length, 12);
      expect(api.cachedFleet, same(fleet));
      expect(api.cachedFleetAt, fixedNow);
      expect(fleet.sampleCameras, isEmpty);
      expect(queries.where((q) => q.contains('sort:display_name:asc')), [
        'in:camera_sources sort:display_name:asc,id:asc limit:50',
      ]);
    });

    test('CameraFleetSnapshot cache JSON round-trips, caps lists, and rejects corrupt data', () {
      final fixedNow = DateTime.utc(2026, 6, 15, 14, 30, 0);
      final sampleCameras = List.generate(
        60,
        (i) => CameraSource.fromJson({
          'id':
              '00000000-0000-4000-8000-${(i + 1).toString().padLeft(12, '0')}',
          'display_name': 'Bay ${i + 1}',
          'device_uid': 'sr:cam-${i + 1}',
          'vendor': 'Acme Optics',
          'vendor_camera_id': 'vc-${i + 1}',
          'availability_status': i == 0 ? 'unavailable' : 'available',
          'availability_reason': i == 0 ? 'timeout' : null,
          'lifecycle_state': 'active',
          'site': 'North campus',
          'last_activity_at': fixedNow.toIso8601String(),
          'last_event_at': fixedNow
              .subtract(Duration(minutes: i))
              .toIso8601String(),
          'last_event_type': i < 15 ? 'motion' : null,
          'updated_at': fixedNow.toIso8601String(),
          'stream_profiles': [
            {
              'id': 'prof-${i + 1}',
              'profile_name': 'main',
              'codec_hint': 'h264',
              'container_hint': 'fmp4',
              'rtsp_transport': 'tcp',
              'vendor_profile_id': 'vp-${i + 1}',
              'last_seen_at': fixedNow.toIso8601String(),
            },
          ],
        }),
      );
      final original = CameraFleetSnapshot(
        totalCount: 60,
        onlineCount: 59,
        offlineCount: 1,
        unknownCount: 0,
        asOf: fixedNow,
        groups: {
          CameraGroupBy.vendor: const [
            CameraGroupSummary(
              id: 'Acme Optics',
              rawKey: 'Acme Optics',
              label: 'Acme Optics',
              groupBy: CameraGroupBy.vendor,
              totalCount: 60,
              offlineCount: 1,
              onlineCount: 59,
              unknownCount: 0,
              fraction: 1.0,
            ),
          ],
        },
        recentMotion: sampleCameras.take(15).toList(),
        sampleCameras: sampleCameras,
      );

      final encoded = jsonDecode(jsonEncode(original.toCacheJson())) as Map;
      final roundTripped = CameraFleetSnapshot.fromCacheJson(
        Map<String, Object?>.from(encoded),
      );

      expect(roundTripped, isNotNull);
      expect(roundTripped!.totalCount, 60);
      expect(roundTripped.onlineCount, 59);
      expect(roundTripped.offlineCount, 1);
      expect(roundTripped.asOf, fixedNow);
      expect(roundTripped.recentMotion.length, kMaxRecentMotionCameras);
      expect(roundTripped.sampleCameras.length, kMaxCachedSampleCameras);
      expect(roundTripped.sampleCameras.first.vendor, 'Acme Optics');
      expect(roundTripped.sampleCameras.first.availabilityReason, 'timeout');
      expect(
        roundTripped.sampleCameras.first.streamProfiles.single.codecHint,
        'h264',
      );
      expect(
        roundTripped.groups[CameraGroupBy.vendor]!.single.label,
        'Acme Optics',
      );
      expect(roundTripped.groups[CameraGroupBy.vendor]!.single.offlineCount, 1);

      // Corrupt payloads gracefully return null.
      expect(CameraFleetSnapshot.fromCacheJson(<String, Object?>{}), isNull);
      expect(
        CameraFleetSnapshot.fromCacheJson({
          'total_count': -1,
          'online_count': 0,
          'offline_count': 0,
          'unknown_count': 0,
          'as_of': fixedNow.toIso8601String(),
        }),
        isNull,
      );
      expect(
        CameraFleetSnapshot.fromCacheJson({
          'total_count': 1,
          'online_count': 1,
          'offline_count': 0,
          'unknown_count': 0,
          'as_of': 'not-a-date',
        }),
        isNull,
      );
      expect(
        CameraFleetSnapshot.fromCacheJson({
          'total_count': 1,
          'online_count': 1,
          'offline_count': 0,
          'unknown_count': 0,
          'as_of': fixedNow.toIso8601String(),
          'groups': 'corrupt',
        }),
        isNull,
      );
      expect(
        CameraGroupSummary.fromCacheJson({
          'id': 'g1',
          'label': 'Bad',
          'group_by': 'unknown_dimension',
          'total_count': 1,
          'offline_count': 0,
          'online_count': 1,
          'unknown_count': 0,
        }),
        isNull,
      );
    });

    test('InstallationStore persists cached camera fleet per installation and wipes on sign-out', () async {
      final store = InstallationStore(InMemoryKeyValueStore());
      const instA = '00000000-0000-4000-8000-00000000a001';
      const instB = '00000000-0000-4000-8000-00000000b001';
      final cachedAt = DateTime.utc(2026, 6, 15, 14, 30, 0);
      final snapshotJson = <String, Object?>{
        'total_count': 2,
        'online_count': 2,
        'offline_count': 0,
        'unknown_count': 0,
        'as_of': cachedAt.toIso8601String(),
      };

      expect(await store.loadCachedCameraFleet(instA, now: cachedAt), isNull);

      await store.saveCachedCameraFleet(
        instA,
        snapshotJson,
        cachedAt: cachedAt,
      );
      final loadedA = await store.loadCachedCameraFleet(instA, now: cachedAt);
      expect(loadedA, isNotNull);
      expect(loadedA!.cachedAt, cachedAt);
      expect(loadedA.snapshot['total_count'], 2);
      expect(await store.loadCachedCameraFleet(instB, now: cachedAt), isNull);

      await store.saveCachedCameraFleet(
        instB,
        snapshotJson,
        cachedAt: cachedAt,
      );
      await store.wipeForSignOut(instA);
      expect(await store.loadCachedCameraFleet(instA, now: cachedAt), isNull);
      expect(
        await store.loadCachedCameraFleet(instB, now: cachedAt),
        isNotNull,
      );
    });

    test('CameraApi.loadCameraFleetSummary resolves small fleet in 1 parallel round-trip', () async {
      final fixedNow = DateTime.utc(2026, 6, 15, 14, 30, 0);
      final queries = <String>[];
      final gate = Completer<void>();

      final http = _FakeHttpClient((request) async {
        final body = jsonDecode(utf8.decode(request.body!)) as Map;
        final query = body['query'] as String;
        queries.add(query);
        await gate.future;
        if (query.contains('by availability_status')) {
          return _jsonResponse(200, {
            'results': [
              {'availability_status': 'available', 'cameras': 2},
              {'availability_status': 'unavailable', 'cameras': 1},
            ],
          });
        }
        if (query.contains('sort:display_name:asc')) {
          return _jsonResponse(200, {
            'results': [
              {
                'id': _camId,
                'display_name': 'North entrance',
                'availability_status': 'available',
                'vendor': 'Acme Optics',
              },
              {
                'id': '00000000-0000-4000-8000-000000000102',
                'display_name': 'East gate',
                'availability_status': 'available',
                'vendor': 'Acme Optics',
              },
              {
                'id': '00000000-0000-4000-8000-000000000103',
                'display_name': 'West dock',
                'availability_status': 'unavailable',
                'vendor': 'Bay Vision',
              },
            ],
          });
        }
        if (query.contains('last_event_type:"motion"')) {
          return _jsonResponse(200, {
            'results': [
              {
                'id': _camId,
                'display_name': 'North entrance',
                'availability_status': 'available',
                'last_event_type': 'motion',
                'last_event_at': fixedNow.toIso8601String(),
              },
            ],
          });
        }
        return _jsonResponse(500, {'error': 'unexpected_query'});
      });

      final api = _makeApi(http, now: () => fixedNow);
      final fleetFuture = api.loadCameraFleetSummary();
      // Yield once so all Phase 1 requests start before the gate opens.
      await Future<void>.delayed(Duration.zero);

      expect(queries.length, 3);
      expect(queries.any((q) => q.contains('by availability_status')), isTrue);
      expect(queries.any((q) => q.contains('sort:display_name:asc')), isTrue);
      expect(
        queries.any((q) => q.contains('last_event_type:"motion"')),
        isTrue,
      );

      gate.complete();
      final fleet = await fleetFuture;

      // No Phase 2 grouped stats queries issued for small fleets (<= 25).
      expect(queries.length, 3);
      expect(queries.any((q) => q.contains('by region')), isFalse);
      expect(queries.any((q) => q.contains('by vendor')), isFalse);
      expect(queries.any((q) => q.contains('by model')), isFalse);
      expect(fleet.isSmallFleet, isTrue);
      expect(fleet.totalCount, 3);
      expect(fleet.sampleCameras.length, 3);
      expect(fleet.recentMotion.single.id, _camId);
      expect(fleet.groups[CameraGroupBy.vendor]!.first.label, 'Bay Vision');
      expect(fleet.groups[CameraGroupBy.vendor]!.first.offlineCount, 1);
    });

    test('CameraApi deduplicates concurrent fleet loads and guards clearFleetCache', () async {
      final fixedNow = DateTime.utc(2026, 6, 15, 14, 30, 0);
      final gate = Completer<void>();
      var requestCount = 0;

      final http = _FakeHttpClient((request) async {
        requestCount++;
        final body = jsonDecode(utf8.decode(request.body!)) as Map;
        final query = body['query'] as String;
        await gate.future;
        if (query.contains('by availability_status')) {
          return _jsonResponse(200, {
            'results': [
              {'availability_status': 'available', 'cameras': 1},
            ],
          });
        }
        if (query.contains('sort:display_name:asc')) {
          return _jsonResponse(200, {
            'results': [
              {
                'id': _camId,
                'display_name': 'North entrance',
                'availability_status': 'available',
              },
            ],
          });
        }
        return _jsonResponse(200, {'results': <Object>[]});
      });

      final api = _makeApi(http, now: () => fixedNow);
      final f1 = api.loadCameraFleetSummary();
      final f2 = api.loadCameraFleetSummary();
      await Future<void>.delayed(Duration.zero);

      expect(requestCount, 3);

      // Clearing cache mid-flight prevents stale completion from repopulating.
      api.clearFleetCache();
      gate.complete();
      await Future.wait([f1, f2]);
      expect(api.cachedFleet, isNull);
      expect(api.fleetListenable.value, isNull);
    });

    test('CameraApi.warmFleetCache hydrates from disk, skips fresh refresh, and swallows stale errors', () async {
      var currentNow = DateTime.utc(2026, 6, 15, 14, 30, 0);
      final store = InstallationStore(InMemoryKeyValueStore());
      const instId = '00000000-0000-4000-8000-00000000c001';
      final seeded = CameraFleetSnapshot(
        totalCount: 40,
        onlineCount: 38,
        offlineCount: 2,
        unknownCount: 0,
        asOf: currentNow,
      );
      await store.saveCachedCameraFleet(
        instId,
        seeded.toCacheJson(),
        cachedAt: currentNow,
      );

      var httpCalls = 0;
      final http = _FakeHttpClient((request) async {
        httpCalls++;
        return _jsonResponse(503, {'error': 'down'});
      });

      final api = _makeApi(
        http,
        now: () => currentNow,
        loadDiskCache: () =>
            store.loadCachedCameraFleet(instId, now: currentNow),
        saveDiskCache: (snap, at) =>
            store.saveCachedCameraFleet(instId, snap, cachedAt: at),
      );

      final emissions = <CameraFleetSnapshot?>[];
      api.fleetListenable.addListener(
        () => emissions.add(api.fleetListenable.value),
      );

      // Fresh (+20s): hydrates from disk and makes zero network requests.
      currentNow = currentNow.add(const Duration(seconds: 20));
      await api.warmFleetCache();
      expect(api.cachedFleet?.totalCount, 40);
      expect(api.cachedFleet?.offlineCount, 2);
      expect(emissions.length, 1);
      expect(httpCalls, 0);

      // Stale (+120s): attempts refresh, swallows error, retains cached fleet.
      currentNow = currentNow.add(const Duration(seconds: 120));
      await api.warmFleetCache();
      expect(httpCalls, greaterThan(0));
      expect(api.cachedFleet?.totalCount, 40);
    });

    test('CameraApi.loadCameraFleetSummary evicts cached fleets when access is denied', () async {
      final fixedNow = DateTime.utc(2026, 6, 15, 14, 30, 0);
      const instId = '00000000-0000-4000-8000-00000000d001';
      final store = InstallationStore(InMemoryKeyValueStore());
      var deny = false;
      final http = _FakeHttpClient((request) async {
        if (deny) return _jsonResponse(403, {'error': 'forbidden'});
        final body = jsonDecode(utf8.decode(request.body!)) as Map;
        final query = body['query'] as String;
        if (query.contains('by availability_status')) {
          return _jsonResponse(200, {
            'results': [
              {'availability_status': 'available', 'cameras': 1},
            ],
          });
        }
        if (query.contains('last_event_type:"motion"')) {
          return _jsonResponse(200, {'results': []});
        }
        return _jsonResponse(200, {
          'results': [
            {
              'id': _camId,
              'display_name': 'North entrance',
              'availability_status': 'available',
            },
          ],
        });
      });
      final api = _makeApi(
        http,
        now: () => fixedNow,
        loadDiskCache: () => store.loadCachedCameraFleet(instId, now: fixedNow),
        saveDiskCache: (snap, at) =>
            store.saveCachedCameraFleet(instId, snap, cachedAt: at),
        clearDiskCache: () => store.clearCachedCameraFleet(instId),
      );

      await api.loadCameraFleetSummary();
      await Future<void>.delayed(Duration.zero);
      expect(api.cachedFleet?.totalCount, 1);
      expect(
        await store.loadCachedCameraFleet(instId, now: fixedNow),
        isNotNull,
      );

      deny = true;
      await expectLater(
        api.loadCameraFleetSummary(),
        throwsA(
          isA<CameraApiException>().having((e) => e.statusCode, 'status', 403),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(api.cachedFleet, isNull);
      expect(api.fleetListenable.value, isNull);
      expect(await store.loadCachedCameraFleet(instId, now: fixedNow), isNull);
    });

    test(
      'a denied motion or drill-down query evicts the cached camera fleet',
      () async {
        var mode = 'ok';
        var diskCleared = 0;
        final http = _FakeHttpClient((request) async {
          final body = jsonDecode(utf8.decode(request.body!)) as Map;
          final query = body['query'] as String;
          if (query.contains('by availability_status')) {
            return _jsonResponse(200, {
              'results': [
                {'availability_status': 'available', 'cameras': 1},
              ],
            });
          }
          if (query.contains('last_event_type:"motion"')) {
            if (mode == 'motion403') {
              return _jsonResponse(403, {'error': 'forbidden'});
            }
            if (mode == 'motion503') {
              return _jsonResponse(503, {'error': 'unavailable'});
            }
            return _jsonResponse(200, {'results': []});
          }
          if (query.contains('vendor:')) {
            return _jsonResponse(403, {'error': 'forbidden'});
          }
          return _jsonResponse(200, {
            'results': [
              {
                'id': _camId,
                'display_name': 'North entrance',
                'availability_status': 'available',
              },
            ],
          });
        });
        final api = _makeApi(http, clearDiskCache: () async => diskCleared++);

        mode = 'motion503';
        await api.loadCameraFleetSummary();
        expect(api.cachedFleet?.totalCount, 1);
        expect(diskCleared, 0);

        mode = 'motion403';
        await expectLater(
          api.loadCameraFleetSummary(),
          throwsA(
            isA<CameraApiException>().having(
              (e) => e.statusCode,
              'status',
              403,
            ),
          ),
        );
        expect(api.cachedFleet, isNull);
        expect(diskCleared, 1);

        mode = 'ok';
        await api.loadCameraFleetSummary();
        expect(api.cachedFleet, isNotNull);
        await expectLater(
          api.listCamerasByGroup(CameraGroupBy.vendor, 'Acme Optics'),
          throwsA(
            isA<CameraApiException>().having(
              (e) => e.statusCode,
              'status',
              403,
            ),
          ),
        );
        expect(api.cachedFleet, isNull);
        expect(api.fleetListenable.value, isNull);
        expect(diskCleared, 2);
      },
    );

    test('CameraApi.loadCameraFleetSummary fails without replacing the cached snapshot when required data fails', () async {
      var mode = 'ok';
      final http = _FakeHttpClient((request) async {
        final body = jsonDecode(utf8.decode(request.body!)) as Map;
        final query = body['query'] as String;
        if (query.contains('by availability_status')) {
          if (mode == 'stats400') {
            return _jsonResponse(400, {'error': 'unsupported'});
          }
          return _jsonResponse(200, {
            'results': [
              {
                'availability_status': 'available',
                'cameras': mode == 'groups500' ? 30 : 1,
              },
            ],
          });
        }
        if (query.contains('sort:display_name:asc')) {
          if (mode == 'sample500') {
            return _jsonResponse(500, {'error': 'down'});
          }
          return _jsonResponse(200, {
            'results': [
              {
                'id': _camId,
                'display_name': 'North entrance',
                'availability_status': 'available',
              },
            ],
          });
        }
        if (query.contains('by model,availability_status')) {
          return _jsonResponse(500, {'error': 'down'});
        }
        return _jsonResponse(200, {'results': <Object>[]});
      });

      final api = _makeApi(http);
      final good = await api.loadCameraFleetSummary();
      expect(good.sampleCameras.single.effectiveName, 'North entrance');

      for (final failing in ['stats400', 'sample500', 'groups500']) {
        mode = failing;
        await expectLater(
          api.loadCameraFleetSummary(),
          throwsA(isA<CameraApiException>()),
          reason: failing,
        );
        expect(api.cachedFleet, same(good), reason: failing);
        expect(api.fleetListenable.value, same(good), reason: failing);
      }
    });

    test(
      'CameraApi.loadCameraFleetSummary pages through every grouped stats row',
      () async {
        final groupRequests = <Map>[];
        final http = _FakeHttpClient((request) async {
          final body = jsonDecode(utf8.decode(request.body!)) as Map;
          final query = body['query'] as String;
          if (query.contains('by availability_status')) {
            return _jsonResponse(200, {
              'results': [
                {'availability_status': 'available', 'cameras': 300},
                {'availability_status': 'missing', 'cameras': 3},
              ],
            });
          }
          if (query.contains('by model,availability_status')) {
            groupRequests.add(body);
            if (body['cursor'] == null) {
              return _jsonResponse(200, {
                'results': [
                  for (var i = 0; i < 200; i++)
                    {
                      'model': 'Model-$i',
                      'availability_status': 'available',
                      'cameras': 1,
                    },
                ],
                'pagination': {'next_cursor': 'model-page-2'},
              });
            }
            return _jsonResponse(200, {
              'results': [
                for (var i = 200; i < 300; i++)
                  {
                    'model': 'Model-$i',
                    'availability_status': 'available',
                    'cameras': 1,
                  },
                {
                  'model': 'Model-299',
                  'availability_status': 'missing',
                  'cameras': 3,
                },
              ],
              'pagination': <String, Object?>{},
            });
          }
          return _jsonResponse(200, {'results': <Object>[]});
        });

        final fleet = await _makeApi(http).loadCameraFleetSummary();

        expect(fleet.offlineCount, 3);
        expect(groupRequests.map((b) => b['cursor']), [null, 'model-page-2']);
        final models = fleet.groups[CameraGroupBy.model]!;
        expect(models.length, 300);
        expect(models.first.label, 'Model-299');
        expect(models.first.offlineCount, 3);
        expect(
          models.fold<int>(0, (sum, g) => sum + g.totalCount),
          fleet.totalCount,
        );
      },
    );

    test('CameraApi.listCamerasByGroup builds safe SRQL, selects the unassigned group, and surfaces 400', () async {
      final queries = <String>[];
      final cursors = <Object?>[];
      var force400 = false;
      final http = _FakeHttpClient((request) async {
        final body = jsonDecode(utf8.decode(request.body!)) as Map;
        final query = body['query'] as String;
        queries.add(query);
        cursors.add(body['cursor']);
        if (force400) {
          return _jsonResponse(400, {'error': 'bad_query'});
        }
        return _jsonResponse(200, {
          'results': [
            {
              'id': _camId,
              'display_name': 'West yard',
              'availability_status': 'missing',
            },
          ],
          'pagination': {'next_cursor': 'c-next'},
        });
      });

      final api = _makeApi(http);
      final page = await api.listCamerasByGroup(
        CameraGroupBy.region,
        'Region "East"',
        availability: 'unavailable',
        search: 'Yard',
        limit: 25,
      );
      expect(queries.last, contains(r'region:"Region \"East\""'));
      expect(
        queries.last,
        contains(
          'availability_status:("unavailable","offline","unreachable",'
          '"down","error","missing")',
        ),
      );
      expect(queries.last, contains('display_name:"%Yard%"'));
      expect(queries.last, contains('sort:display_name:asc,id:asc'));
      expect(page.nextCursor, 'c-next');
      expect(page.cameras.single.isOffline, isTrue);

      await api.listCamerasByGroup(
        CameraGroupBy.vendor,
        null,
        availability: 'available',
        cursor: 'c-next',
        limit: 25,
      );
      expect(queries.last, contains('!vendor:%_%'));
      expect(
        queries.last,
        contains(
          'availability_status:("available","online","active","healthy")',
        ),
      );
      expect(cursors.last, 'c-next');

      await api.listCamerasByGroup(null, null, availability: 'unavailable');
      expect(queries.last, isNot(contains('vendor')));
      expect(queries.last, isNot(contains('region')));

      final byIds = await api.fetchCamerasByIds({
        _camId,
        '00000000-0000-4000-8000-000000000102',
      });
      expect(queries.last, contains('id:('));
      expect(byIds.single.id, _camId);

      final pinned = {
        for (var i = 0; i < 120; i++)
          '00000000-0000-4000-8000-${(1000 + i).toString().padLeft(12, '0')}',
      };
      final beforeBatches = queries.length;
      await api.fetchCamerasByIds(pinned);
      final batchQueries = queries.sublist(beforeBatches);
      expect(batchQueries.length, 3);
      final requestedIds = <String>{
        for (final q in batchQueries)
          ...RegExp(r'"([0-9a-f-]{36})"').allMatches(q).map((m) => m[1]!),
      };
      expect(requestedIds, pinned);

      force400 = true;
      final before = queries.length;
      await expectLater(
        api.listCamerasByGroup(
          CameraGroupBy.region,
          'Region East',
          availability: 'unavailable',
          limit: 25,
        ),
        throwsA(isA<CameraApiException>()),
      );
      expect(queries.length, before + 1);
    });

    test('CameraLiveController preserves live state when peer connects before answer HTTP returns', () async {
      final peerFactory = _FakePeerFactory();
      final http = _FakeHttpClient((request) async {
        final path = request.uri.path;
        if (request.method == 'POST' && path == '/api/camera-relay-sessions') {
          return _jsonResponse(201, {
            'data': {
              'id': _relayId,
              'camera_source_id': _camId,
              'status': 'active',
              'playback_state': 'ready',
              'webrtc_enabled': true,
            },
          });
        }
        if (request.method == 'POST' &&
            path == '/api/camera-relay-sessions/$_relayId/webrtc/session') {
          return _jsonResponse(201, {
            'data': {
              'relay_session_id': _relayId,
              'viewer_session_id': _viewerId,
              'offer_sdp': 'v=0\r\ns=synthetic-offer\r\n',
              'ice_gathering_state': 'complete',
            },
          });
        }
        if (request.method == 'POST' && path.endsWith('/answer')) {
          // Simulate fast ICE/DTLS completing while the answer HTTP response
          // is still in flight.
          peerFactory.created.last.onConnectionState?.call('connected');
          return _jsonResponse(200, {
            'data': {'ice_gathering_state': 'complete'},
          });
        }
        return _jsonResponse(200, {'data': {}});
      });

      final api = _makeApi(http);
      final controller = CameraLiveController(
        api: api,
        cameraSourceId: _camId,
        peerFactory: peerFactory,
        registry: CameraLiveSessionRegistry(),
      );
      addTearDown(controller.dispose);

      await controller.start(tileWidth: 640, tileHeight: 360);
      expect(controller.state.phase, CameraLivePhase.live);
      expect(controller.state.statusLabel, 'Live');
      expect(controller.state.peer, same(peerFactory.created.last));

      await controller.retry();
      expect(
        http.requests.map((r) => r.uri.path),
        isNot(contains('/api/camera-live-budget')),
      );
      expect(
        http.requests.where((r) => r.uri.path == '/api/camera-relay-sessions'),
        hasLength(2),
      );
      expect(controller.state.phase, CameraLivePhase.live);
    });

    test('CameraLiveController uses preloaded webrtc_session without extra POST /webrtc/session', () async {
      var webrtcCreateCalls = 0;
      var answerSubmitted = false;
      final peerFactory = _FakePeerFactory();
      final http = _FakeHttpClient((request) async {
        final path = request.uri.path;
        if (request.method == 'POST' && path == '/api/camera-relay-sessions') {
          return _jsonResponse(201, {
            'data': {
              'id': _relayId,
              'camera_source_id': _camId,
              'status': 'active',
              'playback_state': 'ready',
              'webrtc_enabled': true,
              'webrtc_session': {
                'relay_session_id': _relayId,
                'viewer_session_id': _viewerId,
                'offer_sdp': 'v=0\r\ns=preloaded-offer\r\n',
                'ice_gathering_state': 'complete',
                'remote_ice_candidates': [
                  {
                    'candidate':
                        'candidate:pre 1 UDP 1 192.0.2.5 5000 typ host',
                  },
                ],
              },
            },
          });
        }
        if (request.method == 'POST' && path.endsWith('/webrtc/session')) {
          webrtcCreateCalls++;
          return _jsonResponse(500, {'error': 'should_not_be_called'});
        }
        if (request.method == 'POST' && path.endsWith('/answer')) {
          answerSubmitted = true;
          return _jsonResponse(200, {
            'data': {'ice_gathering_state': 'complete'},
          });
        }
        return _jsonResponse(200, {'data': {}});
      });

      final controller = CameraLiveController(
        api: _makeApi(http),
        cameraSourceId: _camId,
        peerFactory: peerFactory,
        registry: CameraLiveSessionRegistry(),
      );
      addTearDown(controller.dispose);

      await controller.start(tileWidth: 1280, tileHeight: 720);
      expect(webrtcCreateCalls, 0);
      expect(answerSubmitted, isTrue);
      expect(peerFactory.created.single.addedRemoteCandidates, hasLength(1));

      final source = CameraSource.fromJson({
        'id': _camId,
        'display_name': 'Entry Cam',
        'stream_profiles': [
          {'id': 'prof-low', 'profile_name': 'sub'},
          {'id': 'prof-high', 'profile_name': 'main'},
        ],
      });
      expect(source.preferredHighProfileId, 'prof-high');
    });

    test('CameraLiveController starts muted and keeps the mute choice across replacement peers', () async {
      final peerFactory = _FakePeerFactory();
      Completer<void>? viewerCloseGate;
      final http = _FakeHttpClient((request) async {
        final path = request.uri.path;
        if (request.method == 'DELETE' && path.contains('/webrtc/session/')) {
          await viewerCloseGate?.future;
          return _jsonResponse(200, {'data': {}});
        }
        if (request.method == 'POST' && path == '/api/camera-relay-sessions') {
          return _jsonResponse(201, {
            'data': {
              'id': _relayId,
              'camera_source_id': _camId,
              'status': 'active',
              'playback_state': 'ready',
              'webrtc_enabled': true,
              'webrtc_session': {
                'relay_session_id': _relayId,
                'viewer_session_id': _viewerId,
                'offer_sdp': 'v=0\r\ns=preloaded-offer\r\n',
                'ice_gathering_state': 'complete',
              },
            },
          });
        }
        if (request.method == 'POST' && path.endsWith('/answer')) {
          return _jsonResponse(200, {
            'data': {'ice_gathering_state': 'complete'},
          });
        }
        return _jsonResponse(200, {'data': {}});
      });

      final controller = CameraLiveController(
        api: _makeApi(http),
        cameraSourceId: _camId,
        peerFactory: peerFactory,
        registry: CameraLiveSessionRegistry(),
      );
      addTearDown(controller.dispose);
      var notifications = 0;
      controller.addListener(() => notifications++);

      expect(controller.audioMuted, isTrue);
      await controller.start(tileWidth: 1280, tileHeight: 720);
      final first = peerFactory.created.single;
      expect(first.audioMutedAtOffer, isTrue);
      expect(controller.state.hasAudioTrack, isFalse);
      first.onAudioTrack?.call();
      expect(controller.state.hasAudioTrack, isTrue);

      notifications = 0;
      await controller.setAudioMuted(false);
      expect(controller.audioMuted, isFalse);
      expect(first.audioMutedCalls.last, isFalse);
      expect(notifications, 1);

      viewerCloseGate = Completer<void>();
      final retrying = controller.retry();
      await pumpEventQueue();
      expect(first.disposed, isFalse);
      expect(first.audioMutedCalls.last, isTrue);
      expect(controller.state.hasAudioTrack, isFalse);
      expect(controller.audioMuted, isFalse);
      viewerCloseGate.complete();
      await retrying;
      expect(peerFactory.created, hasLength(2));
      expect(first.disposed, isTrue);
      final second = peerFactory.created.last;
      expect(second.audioMutedAtOffer, isFalse);
      expect(controller.state.hasAudioTrack, isFalse);
      first.onAudioTrack?.call();
      expect(controller.state.hasAudioTrack, isFalse);

      await controller.setAudioMuted(true);
      expect(second.audioMutedCalls.last, isTrue);

      await controller.stop();
      await controller.start(tileWidth: 1280, tileHeight: 720);
      expect(peerFactory.created.last.audioMutedAtOffer, isTrue);
    });

    test('FlutterWebRtcPeerFactory configures non-VoIP media audio on Android before creating renderer', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      const channel = MethodChannel('FlutterWebRTC.Method');
      const textureChannel = MethodChannel('FlutterWebRTC/Texture1');
      final calls = <MethodCall>[];
      final prevInitialized = WebRTC.initialized;
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      WebRTC.initialized = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            if (call.method == 'createVideoRenderer') {
              return <String, dynamic>{'textureId': 1};
            }
            return null;
          });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(textureChannel, (call) async => null);
      addTearDown(() {
        WebRTC.initialized = prevInitialized;
        debugDefaultTargetPlatformOverride = null;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(textureChannel, null);
      });

      final peer = await const FlutterWebRtcPeerFactory().create();
      await peer.dispose();

      expect(
        calls.map((c) => c.method).toList(),
        containsAllInOrder(<String>['initialize', 'createVideoRenderer']),
      );
      final initCall = calls.firstWhere((c) => c.method == 'initialize');
      final options = Map<String, dynamic>.from(
        (initCall.arguments as Map<dynamic, dynamic>)['options']
            as Map<dynamic, dynamic>,
      );
      final audioConfig = Map<String, dynamic>.from(
        options['androidAudioConfiguration'] as Map<dynamic, dynamic>,
      );
      expect(audioConfig['manageAudioFocus'], isFalse);
      expect(audioConfig['androidAudioMode'], 'normal');
      expect(audioConfig['androidAudioStreamType'], 'music');
      expect(audioConfig['androidAudioAttributesUsageType'], 'media');
      expect(audioConfig['androidAudioAttributesContentType'], 'movie');
    });
  });

  group('Detections, semantic search, and overlays', () {
    test('parses enums, CameraBbox variants, and rejects degenerate boxes', () {
      expect(CameraDetectionMode.smart.wireName, 'smart');
      expect(CameraDetectionMode.basic.label, 'Basic');
      expect(CameraDetectionCategory.fromWire('person').isSmart, isTrue);
      expect(
        CameraDetectionCategory.fromWire('custom_detection'),
        CameraDetectionCategory.customDetection,
      );
      expect(CameraDetectionCategory.fromWire('motion').isSmart, isFalse);
      expect(
        CameraDetectionCategory.fromWire('unknown_kind'),
        CameraDetectionCategory.all,
      );

      final fromList = CameraBbox.tryFromJson([-0.2, 0.1, 0.8, 1.3]);
      expect(fromList, const CameraBbox(x1: 0.0, y1: 0.1, x2: 0.8, y2: 1.0));

      final fromPrefixed = CameraBbox.tryFromJson({
        'bbox_x1': 0.1,
        'bbox_y1': 0.2,
        'bbox_x2': 0.6,
        'bbox_y2': 0.9,
      });
      expect(
        fromPrefixed,
        const CameraBbox(x1: 0.1, y1: 0.2, x2: 0.6, y2: 0.9),
      );

      final fromXywh = CameraBbox.tryFromJson({
        'x': 0.2,
        'y': 0.3,
        'w': 0.4,
        'h': 0.5,
      });
      expect(fromXywh, isNotNull);
      expect(fromXywh!.x1, closeTo(0.2, 1e-9));
      expect(fromXywh.y1, closeTo(0.3, 1e-9));
      expect(fromXywh.x2, closeTo(0.6, 1e-9));
      expect(fromXywh.y2, closeTo(0.8, 1e-9));

      expect(CameraBbox.tryFromJson([0.5, 0.2, 0.5, 0.8]), isNull);
      expect(CameraBbox.tryFromJson([0.6, 0.2, 0.4, 0.8]), isNull);
      expect(
        CameraBbox.tryFromJson({'x': 0.2, 'y': 0.2, 'w': 0, 'h': 0.3}),
        isNull,
      );
      expect(CameraBbox.tryFromJson([double.nan, 0.1, 0.5, 0.5]), isNull);
    });

    test('parses CameraEventClipsPage, semantic search hit, and overlays', () {
      final page = CameraEventClipsPage.fromJson({
        'data': {
          'camera_source_id': _camId,
          'from_us': 1000000,
          'to_us': 9000000,
          'page': 1,
          'per_page': 24,
          'total_count': 1,
          'total_pages': 1,
          'counts': {'all': 3, 'smart': 1, 'basic': 2, 'person': 1},
          'source_counts': {'visual_ai': 1, 'recording': 2},
          'label_counts': [
            {'label_key': 'person', 'label': 'Person', 'count': 1},
          ],
          'clips': [
            {
              'id': 'clip-1',
              'category': 'person',
              'smart_type': 'smart',
              'source_kind': 'visual_ai',
              'label': 'Person',
              'label_key': 'person',
              'confidence': 0.94,
              'severity_id': 1,
              'occurrence_count': 3,
              'start_us': 2000000,
              'end_us': 6000000,
              'peak_ts_us': 4000000,
              'catalog_entry_id': _blockId1,
              'visual_frame_id': 'frame-1',
              'bbox': [0.1, 0.2, 0.5, 0.8],
              'attributes': {
                'dominant_colors': ['blue', 'gray'],
                'caption_text': 'Person walking near gate',
                'action_tags': ['walking'],
              },
            },
          ],
          'markers': [
            {
              'id': 'clip-1',
              'category': 'person',
              'smart_type': 'smart',
              'source_kind': 'visual_ai',
              'label': 'Person',
              'confidence': 0.94,
              'start_us': 2000000,
              'end_us': 6000000,
              'peak_ts_us': 4000000,
              'visual_frame_id': 'frame-1',
              'bbox': [0.1, 0.2, 0.5, 0.8],
            },
          ],
        },
      });

      expect(page.clips.single.effectiveLabel, 'Person');
      expect(page.clips.single.confidencePercent, 94);
      expect(page.clips.single.duration, const Duration(seconds: 4));
      expect(page.clips.single.dominantColors, ['blue', 'gray']);
      expect(page.clips.single.captionText, 'Person walking near gate');
      expect(page.clips.single.actionTags, ['walking']);
      expect(page.markers.single.visualFrameId, 'frame-1');
      expect(page.labelCounts.single.labelKey, 'person');
      expect(page.counts['smart'], 1);

      final search = CameraSemanticSearchResult.fromJson({
        'data': {
          'query': 'blue jacket',
          'time_basis': 'camera_reported',
          'time_uncertainty': '100 us',
          'results': [
            {
              'camera_source_id': _camId,
              'camera_display_name': 'North gate',
              'catalog_entry_id': _blockId1,
              'visual_frame_id': 'frame-2',
              'clip_start_us': 3000000,
              'clip_end_us': 7000000,
              'best_timeline_ts_us': 5000000,
              'score': 0.87,
              'region_kind': 'object',
              'object_class': 'person',
              'dominant_colors': ['blue'],
              'bbox': [0.2, 0.1, 0.4, 0.7],
              'frame_detections': [
                {
                  'visual_frame_id': 'frame-2',
                  'timeline_ts_us': 5000000,
                  'detections': [
                    {
                      'bbox': [0.2, 0.1, 0.4, 0.7],
                      'object_class': 'person',
                      'score': 0.87,
                    },
                  ],
                },
              ],
            },
          ],
        },
      });
      final hit = search.results.single;
      expect(hit.scorePercent, 87);
      expect(hit.frameDetections.single.objectClass, 'person');
      expect(hit.frameDetections.single.visualFrameId, 'frame-2');
      expect(hit.frameDetections.single.timelineTsUs, 5000000);
    });

    test(
      'CameraApi handles clips 404, overlays 404/503, and search 503/403',
      () async {
        var mode = 0;
        final http = _FakeHttpClient((request) async {
          final path = request.uri.path;
          if (path.endsWith('/timeline/clips')) {
            if (mode == 0) {
              return _jsonResponse(404, {'error': 'not_found'});
            }
            return _jsonResponse(200, {
              'data': {
                'camera_source_id': _camId,
                'from_us': 1000,
                'to_us': 9000,
                'clips': <Object>[],
                'markers': <Object>[],
                'counts': {'all': 0, 'smart': 0, 'basic': 0},
              },
            });
          }
          if (path.endsWith('/timeline/overlays')) {
            if (mode == 0) return _jsonResponse(404, {});
            if (mode == 1) return _jsonResponse(503, {});
            return _jsonResponse(200, {
              'data': {
                'vantage_available': true,
                'detections': [
                  {
                    'visual_frame_id': 'frame-9',
                    'timeline_ts_us': 5000000,
                    'bbox': [0.1, 0.1, 0.4, 0.6],
                    'object_class': 'vehicle',
                    'score': 0.91,
                  },
                ],
              },
            });
          }
          if (path == '/api/cameras/search') {
            if (mode == 0) {
              return _jsonResponse(
                503,
                {'error': 'search_embedder_unavailable'},
                headers: {'retry-after': '5'},
              );
            }
            if (mode == 1) {
              return _jsonResponse(403, {'error': 'forbidden'});
            }
            return _jsonResponse(200, {
              'data': {'query': 'red van', 'results': <Object>[]},
            });
          }
          return _jsonResponse(404, {});
        });

        final api = _makeApi(http);

        // Clips 404 -> route_not_found
        await expectLater(
          api.fetchTimelineClips(_camId, fromUs: 1000, toUs: 9000),
          throwsA(
            isA<CameraApiException>()
                .having((e) => e.code, 'code', 'route_not_found')
                .having((e) => e.statusCode, 'statusCode', 404),
          ),
        );
        // Overlays 404/503 -> clean unavailable result
        expect(
          (await api.fetchTimelineOverlays(
            _camId,
            fromUs: 1000,
            toUs: 9000,
          )).vantageAvailable,
          isFalse,
        );
        // Search 503 -> search_unavailable
        await expectLater(
          api.searchClips(query: 'red van', cameraSourceId: _camId),
          throwsA(
            isA<CameraApiException>()
                .having((e) => e.code, 'code', 'search_unavailable')
                .having((e) => e.statusCode, 'statusCode', 503),
          ),
        );

        mode = 1;
        expect(
          (await api.fetchTimelineOverlays(
            _camId,
            fromUs: 1000,
            toUs: 9000,
          )).vantageAvailable,
          isFalse,
        );
        await expectLater(
          api.searchClips(query: 'red van'),
          throwsA(
            isA<CameraApiException>().having(
              (e) => e.code,
              'code',
              'forbidden',
            ),
          ),
        );

        mode = 2;
        final clips = await api.fetchTimelineClips(
          _camId,
          fromUs: 1000,
          toUs: 9000,
          mode: CameraDetectionMode.smart,
          category: CameraDetectionCategory.person,
          minConfidence: 70,
          mutedSources: {'mqtt', 'plugin'},
          mutedLabels: ['wind', 'shadow'],
          minSeverity: 2,
        );
        expect(clips.clips, isEmpty);
        final clipReq = http.requests.last.uri.queryParameters;
        expect(clipReq['mode'], 'smart');
        expect(clipReq['category'], 'person');
        expect(clipReq['min_confidence'], '70');
        expect(clipReq['muted_sources'], 'mqtt,plugin');
        expect(clipReq['muted_labels'], 'shadow,wind');
        expect(clipReq['min_severity'], '2');

        final overlays = await api.fetchTimelineOverlays(
          _camId,
          fromUs: 1000,
          toUs: 9000,
          highlightFrameId: 'frame-9',
          minConfidence: 60,
        );
        expect(overlays.vantageAvailable, isTrue);
        expect(overlays.detections.single.objectClass, 'vehicle');

        await api.searchClips(
          query: '  red van  ',
          cameraSourceId: _camId,
          fromUs: 1000,
          toUs: 9000,
          objectClass: 'vehicle',
          color: 'red',
          limit: 15,
        );
        expect(http.requests.last.uri.queryParameters, {
          'q': 'red van',
          'limit': '15',
          'camera_source_id': _camId,
          'from_us': '1000',
          'to_us': '9000',
          'object_class': 'vehicle',
          'color': 'red',
        });
      },
    );

    test('controller smart default, 404 fallback, semantic search, playClip, and overlays', () async {
      final day = DateTime(2026, 12, 25);
      final dayStartUs = day.toUtc().microsecondsSinceEpoch;
      final dayEndUs = DateTime(2026, 12, 26).toUtc().microsecondsSinceEpoch;
      final b1Start = dayStartUs + const Duration(hours: 1).inMicroseconds;
      final b1End = dayStartUs + const Duration(hours: 2).inMicroseconds;
      final clipStartUs = b1Start + const Duration(seconds: 30).inMicroseconds;
      final clipEndUs = clipStartUs + const Duration(seconds: 6).inMicroseconds;

      var hasSmart = false;
      var clips404 = false;
      var search503 = false;
      final overlayCompleter = Completer<MobileHttpResponse>();

      final http = _FakeHttpClient((request) async {
        final path = request.uri.path;
        if (path.endsWith('/timeline')) {
          return _jsonResponse(200, {
            'data': {
              'camera_source_id': _camId,
              'from_us': dayStartUs,
              'to_us': dayEndUs,
              'blocks': [
                {
                  'id': _blockId1,
                  'camera_source_id': _camId,
                  'timeline_start_us': b1Start,
                  'timeline_end_us': b1End,
                  'playable?': true,
                },
              ],
              'gaps': <Object>[],
              'buckets': <Object>[],
            },
          });
        }
        if (path.endsWith('/timeline/clips')) {
          if (clips404) return _jsonResponse(404, {});
          final mode = request.uri.queryParameters['mode'];
          if (mode == 'smart' && !hasSmart) {
            return _jsonResponse(200, {
              'data': {
                'camera_source_id': _camId,
                'from_us': dayStartUs,
                'to_us': dayEndUs,
                'clips': <Object>[],
                'counts': {'all': 1, 'smart': 0, 'basic': 1},
                'total_count': 0,
              },
            });
          }
          return _jsonResponse(200, {
            'data': {
              'camera_source_id': _camId,
              'from_us': dayStartUs,
              'to_us': dayEndUs,
              'total_count': 1,
              'counts': {
                'all': 1,
                'smart': hasSmart ? 1 : 0,
                'basic': hasSmart ? 0 : 1,
              },
              'clips': [
                {
                  'id': hasSmart ? 'smart-1' : 'rec-1',
                  'category': hasSmart ? 'person' : 'recording',
                  'smart_type': hasSmart ? 'smart' : 'basic',
                  'start_us': clipStartUs,
                  'end_us': clipEndUs,
                  'peak_ts_us': clipStartUs + 2000000,
                  'visual_frame_id': hasSmart ? 'frame-p1' : null,
                  'confidence': hasSmart ? 0.92 : null,
                  'bbox': hasSmart ? [0.1, 0.2, 0.4, 0.8] : null,
                },
              ],
            },
          });
        }
        if (path.endsWith('/playback')) {
          final body = jsonDecode(utf8.decode(request.body!)) as Map;
          return _jsonResponse(201, {
            'data': {
              'playlist_path':
                  '/api/mobile/v1/media/cameras/$_camId/playlist.m3u8?media_token=t1',
              'expires_at': '2026-12-26T00:00:00Z',
              'from_us': body['from_us'],
              'to_us': body['to_us'],
            },
          });
        }
        if (path.endsWith('/timeline/overlays')) {
          return overlayCompleter.future;
        }
        if (path == '/api/cameras/search') {
          if (search503) {
            return _jsonResponse(503, {'error': 'search_embedder_unavailable'});
          }
          return _jsonResponse(200, {
            'data': {
              'query': 'person',
              'results': [
                {
                  'camera_source_id': _camId,
                  'camera_display_name': 'Front door',
                  'visual_frame_id': 'frame-s1',
                  'clip_start_us': clipStartUs,
                  'clip_end_us': clipEndUs,
                  'best_timeline_ts_us': clipStartUs + 1000000,
                  'score': 0.88,
                  'object_class': 'person',
                  'bbox': [0.2, 0.2, 0.5, 0.9],
                },
              ],
            },
          });
        }
        return _jsonResponse(404, {});
      });

      final controller = CameraRecordingsController(
        api: _makeApi(http),
        cameraSourceId: _camId,
        baseUri: Uri.parse(_baseUriString),
        initialDay: day,
      );
      addTearDown(controller.dispose);

      // Smart empty + all > 0 STAYS in Smart mode (no auto-fallback to raw recordings).
      await controller.loadDay(day);
      expect(controller.state.clipsSupported, isTrue);
      expect(controller.state.clipsMode, CameraDetectionMode.smart);
      expect(controller.state.clipsPage?.clips, isEmpty);

      // Explicit switch to All loads the non-smart item.
      await controller.setClipsMode(CameraDetectionMode.all);
      expect(controller.state.clipsMode, CameraDetectionMode.all);
      expect(controller.state.clipsPage?.clips.single.id, 'rec-1');

      // Smart > 0 on a new day resets back to Smart.
      hasSmart = true;
      final nextDay = DateTime(2026, 12, 24);
      await controller.loadDay(nextDay);
      expect(controller.state.clipsMode, CameraDetectionMode.smart);
      expect(controller.state.clipsPage?.clips.single.id, 'smart-1');
      expect(controller.smartClips.single.id, 'smart-1');

      // Visibility filters reload from page 1 with query parameters and persist.
      await controller.toggleMutedSource('mqtt');
      await controller.toggleMutedLabel('tree_sway');
      await controller.setMinSeverity(3);
      expect(controller.state.mutedSources, {'mqtt'});
      expect(controller.state.mutedLabels, {'tree_sway'});
      expect(controller.state.minSeverity, 3);
      expect(controller.state.activeVisibilityFilterCount, 3);
      final lastVisParams = http.requests
          .lastWhere((r) => r.uri.path.endsWith('/timeline/clips'))
          .uri
          .queryParameters;
      expect(lastVisParams['muted_sources'], 'mqtt');
      expect(lastVisParams['muted_labels'], 'tree_sway');
      expect(lastVisParams['min_severity'], '3');
      expect(lastVisParams['page'], '1');

      await controller.toggleMutedSource('mqtt');
      expect(controller.state.mutedSources, isEmpty);
      await controller.resetVisibilityFilters();
      expect(controller.state.mutedSources, isEmpty);
      expect(controller.state.mutedLabels, isEmpty);
      expect(controller.state.minSeverity, 0);
      expect(controller.state.hasActiveVisibilityFilters, isFalse);
      final resetParams = http.requests
          .lastWhere((r) => r.uri.path.endsWith('/timeline/clips'))
          .uri
          .queryParameters;
      expect(resetParams.containsKey('muted_sources'), isFalse);
      expect(resetParams.containsKey('muted_labels'), isFalse);
      expect(resetParams.containsKey('min_severity'), isFalse);

      // Reconciliation & clamping.
      await controller.setClipsCategory(CameraDetectionCategory.motion);
      expect(controller.state.clipsMode, CameraDetectionMode.basic);
      await controller.setClipsMode(CameraDetectionMode.smart);
      expect(controller.state.clipsCategory, CameraDetectionCategory.all);
      await controller.setMinConfidence(10);
      expect(controller.state.minConfidence, 30);
      await controller.setMinConfidence(99);
      expect(controller.state.minConfidence, 95);

      // Semantic search 503 + success.
      search503 = true;
      await controller.runSemanticSearch('person');
      expect(controller.state.searchUnavailable, isTrue);
      expect(controller.state.searchExecuted, isTrue);
      search503 = false;
      await controller.runSemanticSearch('person', objectClass: 'person');
      expect(controller.state.searchUnavailable, isFalse);
      expect(controller.state.searchResults, hasLength(1));

      // playClip pre-rolls by 2s, seeds bbox immediately, and loads overlays.
      await controller.setMinConfidence(50);
      final clip = controller.state.clipsPage!.clips.single;
      final window = await controller.playClip(clip);
      expect(window, isNotNull);
      expect(window!.fromUs, clipStartUs - 2000000);
      expect(controller.state.selectedClipId, 'smart-1');
      expect(controller.state.highlightFrameId, 'frame-p1');
      expect(
        controller.activeOverlaysAt(const Duration(seconds: 4)),
        hasLength(1),
      );

      // Server overlay replaces seed once resolved.
      overlayCompleter.complete(
        _jsonResponse(200, {
          'data': {
            'vantage_available': true,
            'detections': [
              {
                'visual_frame_id': 'frame-p1',
                'timeline_ts_us': clipStartUs + 2000000,
                'bbox': [0.1, 0.2, 0.4, 0.8],
                'object_class': 'person',
                'score': 0.96,
              },
              {
                'visual_frame_id': 'frame-low',
                'timeline_ts_us': clipStartUs + 2000000,
                'bbox': [0.5, 0.5, 0.6, 0.6],
                'object_class': 'animal',
                'score': 0.35,
              },
            ],
          },
        }),
      );
      await Future<void>.delayed(Duration.zero);
      final matched = controller.activeOverlaysAt(const Duration(seconds: 4));
      expect(matched, hasLength(1));
      expect(matched.single.score, 0.96);
      expect(controller.activeOverlaysAt(const Duration(seconds: 20)), isEmpty);

      controller.toggleOverlays();
      expect(controller.state.showOverlays, isFalse);
      expect(controller.activeOverlaysAt(const Duration(seconds: 4)), isEmpty);

      // 404 fallback leaves coverage intact.
      clips404 = true;
      await controller.loadDay(day);
      expect(controller.state.clipsSupported, isFalse);
      expect(controller.state.coverage, isNotNull);
      expect(controller.playableBlocks, hasLength(1));
    });

    test('activeWindowMarkers filters by overlap, excludes recordings, and orders smart on top', () async {
      final day = DateTime(2026, 12, 25);
      final dayStartUs = day.toUtc().microsecondsSinceEpoch;
      final dayEndUs = DateTime(2026, 12, 26).toUtc().microsecondsSinceEpoch;
      final winStart = dayStartUs + const Duration(hours: 1).inMicroseconds;
      final winEnd = winStart + const Duration(minutes: 10).inMicroseconds;

      final http = _FakeHttpClient((request) async {
        final path = request.uri.path;
        if (path.endsWith('/timeline')) {
          return _jsonResponse(200, {
            'data': {
              'camera_source_id': _camId,
              'from_us': dayStartUs,
              'to_us': dayEndUs,
              'blocks': [
                {
                  'id': _blockId1,
                  'camera_source_id': _camId,
                  'timeline_start_us': winStart,
                  'timeline_end_us': winEnd,
                  'playable?': true,
                },
              ],
              'gaps': <Object>[],
              'buckets': <Object>[],
            },
          });
        }
        if (path.endsWith('/timeline/clips')) {
          return _jsonResponse(200, {
            'data': {
              'camera_source_id': _camId,
              'from_us': dayStartUs,
              'to_us': dayEndUs,
              'total_count': 2,
              'counts': {'all': 4, 'smart': 1, 'basic': 2},
              'clips': [
                {
                  'id': 'c-smart',
                  'category': 'person',
                  'smart_type': 'smart',
                  'start_us': winStart + 10000000,
                  'end_us': winStart + 15000000,
                  'peak_ts_us': winStart + 12000000,
                },
                {
                  'id': 'c-basic',
                  'category': 'motion',
                  'smart_type': 'basic',
                  'start_us': winStart + 20000000,
                  'end_us': winStart + 25000000,
                  'peak_ts_us': winStart + 22000000,
                },
              ],
              'markers': [
                {
                  'id': 'm-smart',
                  'category': 'person',
                  'smart_type': 'smart',
                  'start_us': winStart + 10000000,
                  'end_us': winStart + 15000000,
                  'peak_ts_us': winStart + 12000000,
                },
                {
                  'id': 'm-motion',
                  'category': 'motion',
                  'smart_type': 'basic',
                  'start_us': winStart + 20000000,
                  'end_us': winStart + 25000000,
                  'peak_ts_us': winStart + 22000000,
                },
                {
                  'id': 'm-recording',
                  'category': 'recording',
                  'smart_type': 'basic',
                  'start_us': winStart,
                  'end_us': winEnd,
                  'peak_ts_us': winStart,
                },
                {
                  'id': 'm-outside',
                  'category': 'vehicle',
                  'smart_type': 'smart',
                  'start_us': winEnd + 60000000,
                  'end_us': winEnd + 65000000,
                  'peak_ts_us': winEnd + 62000000,
                },
              ],
            },
          });
        }
        if (path.endsWith('/playback')) {
          final body = jsonDecode(utf8.decode(request.body!)) as Map;
          return _jsonResponse(201, {
            'data': {
              'playlist_path':
                  '/api/mobile/v1/media/cameras/$_camId/playlist.m3u8?media_token=t1',
              'expires_at': '2026-12-26T00:00:00Z',
              'from_us': body['from_us'],
              'to_us': body['to_us'],
            },
          });
        }
        if (path.endsWith('/timeline/overlays')) {
          return _jsonResponse(200, {
            'data': {'detections': <Object>[]},
          });
        }
        return _jsonResponse(404, {});
      });

      final controller = CameraRecordingsController(
        api: _makeApi(http),
        cameraSourceId: _camId,
        baseUri: Uri.parse(_baseUriString),
        initialDay: day,
      );
      addTearDown(controller.dispose);

      await controller.loadDay(day);
      expect(controller.smartClips.map((c) => c.id), ['c-smart']);

      await controller.playFrom(
        DateTime.fromMicrosecondsSinceEpoch(winStart, isUtc: true),
      );
      // Smart mode keeps ONLY overlapping smart markers.
      expect(controller.activeWindowMarkers.map((m) => m.id), ['m-smart']);

      // All mode includes basic first and smart last, excluding recording & out-of-window.
      await controller.setClipsMode(CameraDetectionMode.all);
      expect(controller.activeWindowMarkers.map((m) => m.id), [
        'm-motion',
        'm-smart',
      ]);
    });

    testWidgets(
      'CameraDetectionOverlay computes BoxFit.contain rect and ignores pointers',
      (tester) async {
        final letterbox = computeVideoContentRect(const Size(400, 400), 16 / 9);
        expect(letterbox.left, closeTo(0, 0.01));
        expect(letterbox.width, closeTo(400, 0.01));
        expect(letterbox.height, closeTo(225, 0.01));
        expect(letterbox.top, closeTo(87.5, 0.01));

        final pillarbox = computeVideoContentRect(const Size(400, 200), 1.0);
        expect(pillarbox.top, closeTo(0, 0.01));
        expect(pillarbox.width, closeTo(200, 0.01));
        expect(pillarbox.left, closeTo(100, 0.01));

        final projected = projectDetectionBox(
          const CameraBbox(x1: 0.1, y1: 0.2, x2: 0.6, y2: 0.7),
          letterbox,
        );
        expect(projected.left, closeTo(40, 0.01));
        expect(projected.width, closeTo(200, 0.01));

        await tester.pumpWidget(
          const MaterialApp(
            home: SizedBox(
              width: 320,
              height: 180,
              child: CameraDetectionOverlay(
                videoAspectRatio: 16 / 9,
                highlightFrameId: 'f1',
                detections: [
                  CameraOverlayDetection(
                    visualFrameId: 'f1',
                    timelineTsUs: 1000000,
                    bbox: CameraBbox(x1: 0.1, y1: 0.2, x2: 0.5, y2: 0.8),
                    objectClass: 'person',
                    score: 0.94,
                  ),
                ],
              ),
            ),
          ),
        );

        expect(
          find.descendant(
            of: find.byType(CameraDetectionOverlay),
            matching: find.byType(IgnorePointer),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byType(CameraDetectionOverlay),
            matching: find.byType(CustomPaint),
          ),
          findsOneWidget,
        );
      },
    );
  });
}

final _epoch = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
