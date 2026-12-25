import 'dart:convert';
import 'dart:typed_data';

import '../../core/models/json_helpers.dart';
import '../../core/network/api_auth.dart';
import '../../core/network/http_transport.dart';
import '../../core/network/serviceradar_api.dart';
import '../../core/queries/query_builder.dart';
import 'camera_models.dart';

/// Maximum ICE candidates accepted per server request.
const int maxIceCandidateBatchSize = 32;

/// Typed client for camera inventory, snapshots, live relays/WebRTC signaling,
/// timeline coverage, thumbnails, and mobile playback tickets.
///
/// Every request runs through [auth] (so expired tokens auto-refresh on 401)
/// and honors [requestGate] (so zero requests leave while App Lock is engaged).
class CameraApi {
  CameraApi({
    required this.api,
    required this.httpClient,
    required this.baseUri,
    required this.auth,
    this._requestGate,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final ServiceRadarApi api;
  final MobileHttpClient httpClient;
  final Uri baseUri;
  final ApiAuth auth;
  final Future<T> Function<T>(Future<T> Function() action)? _requestGate;
  final DateTime Function() _now;

  Uri _endpoint(String path, [Map<String, String>? query]) {
    final basePath = baseUri.path.endsWith('/')
        ? baseUri.path.substring(0, baseUri.path.length - 1)
        : baseUri.path;
    return Uri(
      scheme: baseUri.scheme,
      host: baseUri.host,
      port: baseUri.hasPort ? baseUri.port : null,
      path: '$basePath$path',
      queryParameters: (query == null || query.isEmpty) ? null : query,
    );
  }

  Future<MobileHttpResponse> _execute(MobileHttpRequest request) {
    final gate = _requestGate;
    if (gate == null) return httpClient.send(request);
    return gate(() => httpClient.send(request));
  }

  Future<MobileHttpResponse> _sendAuthorized({
    required String method,
    required String path,
    Map<String, String>? query,
    String accept = 'application/json',
    String? contentType,
    Object? jsonBody,
  }) {
    final bodyBytes = jsonBody == null
        ? null
        : Uint8List.fromList(utf8.encode(jsonEncode(jsonBody)));
    final uri = _endpoint(path, query);

    return auth.run((accessToken) async {
      final response = await _execute(
        MobileHttpRequest(
          method: method,
          uri: uri,
          headers: {
            'accept': accept,
            'content-type': ?contentType,
            if (accessToken.isNotEmpty) 'authorization': 'Bearer $accessToken',
          },
          body: bodyBytes,
        ),
      );
      // Let ApiAuth intercept 401 so it refreshes the token and retries once.
      if (response.statusCode == 401) {
        throw MobileHttpException(
          kind: MobileHttpErrorKind.httpStatus,
          statusCode: 401,
          responseHeaders: response.headers,
        );
      }
      return response;
    });
  }

  /// Queries `in:camera_sources` via SRQL with safe quoting and a minimal
  /// fallback when the server rejects optional filters with HTTP 400.
  Future<CameraPage> listCameras({
    String? search,
    String? availability,
    String? vendor,
    String? cursor,
    int limit = 50,
  }) async {
    final clampedLimit = limit.clamp(1, 200);
    final query = _buildCameraListQuery(
      search: search,
      availability: availability,
      vendor: vendor,
      limit: clampedLimit,
    );

    try {
      final result = await auth.run(
        (token) => api.runSrqlQuery(
          baseUri: baseUri,
          accessToken: token,
          query: query,
          cursor: cursor,
          limit: clampedLimit,
        ),
      );
      return _toCameraPage(result.results, result.pagination.nextCursor);
    } on MobileHttpException catch (error) {
      if (error.statusCode != 400) {
        throw _mapHttpException(error);
      }
      final fallback = 'in:camera_sources limit:$clampedLimit';
      try {
        final result = await auth.run(
          (token) => api.runSrqlQuery(
            baseUri: baseUri,
            accessToken: token,
            query: fallback,
            cursor: cursor,
            limit: clampedLimit,
          ),
        );
        return _toCameraPage(result.results, result.pagination.nextCursor);
      } on MobileHttpException catch (fallbackError) {
        throw _mapHttpException(fallbackError);
      }
    }
  }

  String _buildCameraListQuery({
    String? search,
    String? availability,
    String? vendor,
    required int limit,
  }) {
    final parts = <String>['in:camera_sources'];
    final trimmedSearch = search?.trim();
    if (trimmedSearch != null && trimmedSearch.isNotEmpty) {
      parts.add('display_name:%${_escapeLikeValue(trimmedSearch)}%');
    }
    final trimmedAvailability = availability?.trim();
    if (trimmedAvailability != null && trimmedAvailability.isNotEmpty) {
      parts.add('availability_status:${srqlQuote(trimmedAvailability)}');
    }
    final trimmedVendor = vendor?.trim();
    if (trimmedVendor != null && trimmedVendor.isNotEmpty) {
      parts.add('vendor:${srqlQuote(trimmedVendor)}');
    }
    parts.add('sort:display_name:asc');
    parts.add('limit:$limit');
    return parts.join(' ');
  }

  String _escapeLikeValue(String value) {
    return value
        .replaceAll(r'\', r'\\')
        .replaceAll('"', r'\"')
        .replaceAll('\n', ' ')
        .replaceAll('\r', ' ');
  }

  CameraPage _toCameraPage(
    List<Map<String, Object?>> rows,
    String? nextCursor,
  ) {
    final cameras = <CameraSource>[];
    for (final row in rows) {
      final camera = CameraSource.fromJson(row);
      if (camera.id.isNotEmpty) {
        cameras.add(camera);
      }
    }
    return CameraPage(
      cameras: List.unmodifiable(cameras),
      nextCursor: nextCursor,
    );
  }

  /// `GET /api/cameras/:id/snapshot`.
  Future<CameraSnapshotResult> fetchSnapshot(String cameraSourceId) async {
    final MobileHttpResponse response;
    try {
      response = await _sendAuthorized(
        method: 'GET',
        path: '/api/cameras/${Uri.encodeComponent(cameraSourceId)}/snapshot',
        accept: 'image/jpeg, application/json',
      );
    } on MobileHttpException catch (error) {
      if (error.statusCode == 401 || error.statusCode == 403) {
        throw _mapHttpException(error);
      }
      return CameraSnapshotError(
        error.userMessage,
        retryAfter: error.retryAfter ?? const Duration(seconds: 30),
      );
    }

    if (response.statusCode == 200) {
      return CameraSnapshotImage(
        response.bodyBytes,
        capturedAt: asDateTime(response.header('x-camera-captured-at')),
        imageSource: response.header('x-camera-image-source'),
      );
    }

    final map = _decodeJsonMap(response.bodyBytes);
    final retryAfter = parseRetryAfter(
      response.header('retry-after'),
      now: _now(),
    );

    if (response.statusCode == 404) {
      final reason = asString(map?['reason']) ?? 'unavailable';
      final defaultRetry = reason == 'pending'
          ? const Duration(seconds: 5)
          : const Duration(seconds: 60);
      return CameraSnapshotNotAvailable(
        reason: reason,
        availabilityStatus: asString(map?['availability_status']),
        retryAfter: retryAfter ?? defaultRetry,
      );
    }

    if (response.statusCode == 409 &&
        asString(map?['error']) == 'camera_retired') {
      return const CameraSnapshotRetired(
        'This camera was removed, so it has no snapshot.',
      );
    }

    if (response.statusCode == 403) {
      throw const CameraApiException(
        code: 'forbidden',
        statusCode: 403,
        userMessage: 'You do not have permission to view this camera.',
      );
    }

    return CameraSnapshotError(
      response.statusCode == 503
          ? 'Camera snapshot is temporarily unavailable.'
          : 'Could not load camera snapshot.',
      retryAfter: retryAfter ?? const Duration(seconds: 30),
    );
  }

  /// `GET /api/camera-live-budget` (returns `null` when the route returns 404).
  Future<CameraLiveBudget?> fetchLiveBudget() async {
    final MobileHttpResponse response;
    try {
      response = await _sendAuthorized(
        method: 'GET',
        path: '/api/camera-live-budget',
      );
    } on MobileHttpException catch (error) {
      throw _mapHttpException(error);
    }

    if (response.statusCode == 404) return null;
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _mapErrorResponse(response);
    }
    final map = _decodeJsonMap(response.bodyBytes);
    if (map == null) {
      throw const CameraApiException(
        code: 'invalid_response',
        userMessage: 'Live budget response could not be read.',
      );
    }
    return CameraLiveBudget.fromJson(map);
  }

  /// `POST /api/camera-relay-sessions`.
  Future<CameraRelaySession> openRelaySession(
    String cameraSourceId, {
    int? tileWidth,
    int? tileHeight,
    String? streamProfileId,
  }) async {
    final hasTile =
        tileWidth != null &&
        tileWidth > 0 &&
        tileHeight != null &&
        tileHeight > 0;
    final hasProfile = streamProfileId != null && streamProfileId.isNotEmpty;

    final primaryBody = <String, Object?>{
      'camera_source_id': cameraSourceId,
      if (hasTile) 'tile': {'width': tileWidth, 'height': tileHeight},
      if (!hasTile && hasProfile) 'stream_profile_id': streamProfileId,
    };

    MobileHttpResponse response = await _sendRelayOpen(primaryBody);
    if (response.statusCode == 400 && hasTile && hasProfile) {
      response = await _sendRelayOpen({
        'camera_source_id': cameraSourceId,
        'stream_profile_id': streamProfileId,
      });
    }

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _mapErrorResponse(response);
    }
    final map = _decodeJsonMap(response.bodyBytes);
    if (map == null) {
      throw const CameraApiException(
        code: 'invalid_response',
        userMessage: 'The live session response could not be read.',
      );
    }
    return CameraRelaySession.fromJson(map);
  }

  Future<MobileHttpResponse> _sendRelayOpen(Map<String, Object?> body) async {
    try {
      return await _sendAuthorized(
        method: 'POST',
        path: '/api/camera-relay-sessions',
        contentType: 'application/json',
        jsonBody: body,
      );
    } on MobileHttpException catch (error) {
      throw _mapHttpException(error);
    }
  }

  /// `GET /api/camera-relay-sessions/:id`.
  Future<CameraRelaySession> getRelaySession(String relaySessionId) async {
    final response = await _sendJsonOrThrow(
      method: 'GET',
      path: '/api/camera-relay-sessions/${Uri.encodeComponent(relaySessionId)}',
    );
    final map = _decodeJsonMap(response.bodyBytes);
    if (map == null) {
      throw const CameraApiException(
        code: 'invalid_response',
        userMessage: 'The live session status could not be read.',
      );
    }
    return CameraRelaySession.fromJson(map);
  }

  /// `POST /api/camera-relay-sessions/:id/close`.
  Future<CameraRelaySession> closeRelaySession(
    String relaySessionId, {
    String reason = 'viewer_closed',
  }) async {
    final response = await _sendJsonOrThrow(
      method: 'POST',
      path:
          '/api/camera-relay-sessions/${Uri.encodeComponent(relaySessionId)}/close',
      contentType: 'application/json',
      jsonBody: {'reason': reason},
    );
    final map = _decodeJsonMap(response.bodyBytes);
    if (map == null) {
      throw const CameraApiException(
        code: 'invalid_response',
        userMessage: 'The live session close response could not be read.',
      );
    }
    return CameraRelaySession.fromJson(map);
  }

  /// `POST /api/camera-relay-sessions/:id/webrtc/session`.
  Future<CameraWebRtcSession> createWebRtcSession(String relaySessionId) async {
    final response = await _sendJsonOrThrow(
      method: 'POST',
      path:
          '/api/camera-relay-sessions/${Uri.encodeComponent(relaySessionId)}/webrtc/session',
      contentType: 'application/json',
      jsonBody: const <String, Object?>{},
    );
    final map = _decodeJsonMap(response.bodyBytes);
    if (map == null) {
      throw const CameraApiException(
        code: 'invalid_response',
        userMessage: 'The WebRTC session response could not be read.',
      );
    }
    return CameraWebRtcSession.fromJson(
      map,
      fallbackRelaySessionId: relaySessionId,
    );
  }

  /// `POST /api/camera-relay-sessions/:id/webrtc/session/:viewerId/answer`.
  Future<CameraWebRtcSession> submitWebRtcAnswer(
    String relaySessionId,
    String viewerSessionId,
    String sdp,
  ) async {
    final response = await _sendJsonOrThrow(
      method: 'POST',
      path:
          '/api/camera-relay-sessions/${Uri.encodeComponent(relaySessionId)}'
          '/webrtc/session/${Uri.encodeComponent(viewerSessionId)}/answer',
      contentType: 'application/json',
      jsonBody: {'sdp': sdp},
    );
    final map = _decodeJsonMap(response.bodyBytes);
    if (map == null) {
      throw const CameraApiException(
        code: 'invalid_response',
        userMessage: 'The WebRTC answer response could not be read.',
      );
    }
    return CameraWebRtcSession.fromJson(
      map,
      fallbackRelaySessionId: relaySessionId,
      fallbackViewerSessionId: viewerSessionId,
    );
  }

  /// `POST /api/camera-relay-sessions/:id/webrtc/session/:viewerId/candidates`.
  ///
  /// Splits [candidates] into chunks of at most [maxIceCandidateBatchSize] (32).
  Future<void> addWebRtcCandidates(
    String relaySessionId,
    String viewerSessionId,
    List<CameraIceCandidate> candidates,
  ) async {
    if (candidates.isEmpty) return;
    final path =
        '/api/camera-relay-sessions/${Uri.encodeComponent(relaySessionId)}'
        '/webrtc/session/${Uri.encodeComponent(viewerSessionId)}/candidates';

    for (var i = 0; i < candidates.length; i += maxIceCandidateBatchSize) {
      final end = (i + maxIceCandidateBatchSize).clamp(0, candidates.length);
      final chunk = candidates.sublist(i, end);
      final body = chunk.length == 1
          ? <String, Object?>{'candidate': chunk.first.toJson()}
          : <String, Object?>{
              'candidates': chunk.map((c) => c.toJson()).toList(),
            };
      await _sendJsonOrThrow(
        method: 'POST',
        path: path,
        contentType: 'application/json',
        jsonBody: body,
      );
    }
  }

  /// `GET /api/camera-relay-sessions/:id/webrtc/session/:viewerId`.
  Future<CameraWebRtcSession> getWebRtcSession(
    String relaySessionId,
    String viewerSessionId,
  ) async {
    final response = await _sendJsonOrThrow(
      method: 'GET',
      path:
          '/api/camera-relay-sessions/${Uri.encodeComponent(relaySessionId)}'
          '/webrtc/session/${Uri.encodeComponent(viewerSessionId)}',
    );
    final map = _decodeJsonMap(response.bodyBytes);
    if (map == null) {
      throw const CameraApiException(
        code: 'invalid_response',
        userMessage: 'The WebRTC session state could not be read.',
      );
    }
    return CameraWebRtcSession.fromJson(
      map,
      fallbackRelaySessionId: relaySessionId,
      fallbackViewerSessionId: viewerSessionId,
    );
  }

  /// `DELETE /api/camera-relay-sessions/:id/webrtc/session/:viewerId`.
  Future<void> closeWebRtcSession(
    String relaySessionId,
    String viewerSessionId,
  ) async {
    await _sendJsonOrThrow(
      method: 'DELETE',
      path:
          '/api/camera-relay-sessions/${Uri.encodeComponent(relaySessionId)}'
          '/webrtc/session/${Uri.encodeComponent(viewerSessionId)}',
    );
  }

  /// `GET /api/cameras/:id/timeline?from_us=...&to_us=...&bucket_count=...`.
  Future<CameraTimelineCoverage> fetchTimeline(
    String cameraSourceId, {
    required int fromUs,
    required int toUs,
    String? streamProfileId,
    int bucketCount = 96,
  }) async {
    final query = <String, String>{
      'from_us': '$fromUs',
      'to_us': '$toUs',
      'bucket_count': '${bucketCount.clamp(1, 1440)}',
      if (streamProfileId != null && streamProfileId.isNotEmpty)
        'stream_profile_id': streamProfileId,
    };
    final response = await _sendJsonOrThrow(
      method: 'GET',
      path: '/api/cameras/${Uri.encodeComponent(cameraSourceId)}/timeline',
      query: query,
    );
    final map = _decodeJsonMap(response.bodyBytes);
    if (map == null) {
      throw const CameraApiException(
        code: 'invalid_response',
        userMessage: 'The recording timeline could not be read.',
      );
    }
    return CameraTimelineCoverage.fromJson(map);
  }

  /// `GET /api/cameras/:id/timeline/thumbnails/block/:blockId`.
  Future<Uint8List?> fetchBlockThumbnail(
    String cameraSourceId,
    String blockId,
  ) async {
    final MobileHttpResponse response;
    try {
      response = await _sendAuthorized(
        method: 'GET',
        path:
            '/api/cameras/${Uri.encodeComponent(cameraSourceId)}'
            '/timeline/thumbnails/block/${Uri.encodeComponent(blockId)}',
        accept: 'image/jpeg',
      );
    } on MobileHttpException catch (error) {
      if (error.statusCode == 401 || error.statusCode == 403) {
        throw _mapHttpException(error);
      }
      return null;
    }
    if (response.statusCode == 404) return null;
    if (response.statusCode < 200 || response.statusCode >= 300) {
      return null;
    }
    return response.bodyBytes;
  }

  /// `POST /api/mobile/v1/cameras/:id/playback`.
  ///
  /// Never logs or exposes `playlist_path` or `media_token` in exceptions.
  Future<CameraPlaybackWindow> createPlaybackWindow(
    String cameraSourceId, {
    required int fromUs,
    required int toUs,
    String? streamProfileId,
  }) async {
    final response = await _sendJsonOrThrow(
      method: 'POST',
      path:
          '/api/mobile/v1/cameras/${Uri.encodeComponent(cameraSourceId)}/playback',
      contentType: 'application/json',
      jsonBody: {
        'from_us': fromUs,
        'to_us': toUs,
        if (streamProfileId != null && streamProfileId.isNotEmpty)
          'stream_profile_id': streamProfileId,
      },
    );
    final map = _decodeJsonMap(response.bodyBytes);
    final window = map == null ? null : CameraPlaybackWindow.fromJson(map);
    if (window == null || window.playlistPath.isEmpty) {
      throw const CameraApiException(
        code: 'invalid_response',
        userMessage: 'Playback could not be started for this window.',
      );
    }
    return window;
  }

  /// `GET /api/mobile/v1/cameras/:id/ptz`.
  Future<CameraPtzStatus> fetchPtzStatus(String cameraSourceId) async {
    final response = await _sendPtzOrThrow(
      method: 'GET',
      path: '/api/mobile/v1/cameras/${Uri.encodeComponent(cameraSourceId)}/ptz',
    );
    final map = _decodeJsonMap(response.bodyBytes);
    if (map == null) {
      throw const CameraApiException(
        code: 'invalid_response',
        userMessage: 'PTZ status could not be read.',
      );
    }
    return CameraPtzStatus.fromJson(map);
  }

  /// `POST /api/mobile/v1/cameras/:id/ptz/move`.
  Future<void> ptzMove(
    String cameraSourceId, {
    required String holdId,
    required int pan,
    required int tilt,
    required int zoom,
  }) async {
    await _sendPtzOrThrow(
      method: 'POST',
      path:
          '/api/mobile/v1/cameras/${Uri.encodeComponent(cameraSourceId)}/ptz/move',
      contentType: 'application/json',
      jsonBody: {'hold_id': holdId, 'pan': pan, 'tilt': tilt, 'zoom': zoom},
    );
  }

  /// `POST /api/mobile/v1/cameras/:id/ptz/hold`.
  Future<void> ptzHold(String cameraSourceId, {required String holdId}) async {
    await _sendPtzOrThrow(
      method: 'POST',
      path:
          '/api/mobile/v1/cameras/${Uri.encodeComponent(cameraSourceId)}/ptz/hold',
      contentType: 'application/json',
      jsonBody: {'hold_id': holdId},
    );
  }

  /// `POST /api/mobile/v1/cameras/:id/ptz/stop`.
  Future<void> ptzStop(String cameraSourceId) async {
    await _sendPtzOrThrow(
      method: 'POST',
      path:
          '/api/mobile/v1/cameras/${Uri.encodeComponent(cameraSourceId)}/ptz/stop',
      contentType: 'application/json',
      jsonBody: const <String, Object?>{},
    );
  }

  /// `POST /api/mobile/v1/cameras/:id/ptz/preset`.
  Future<void> ptzPreset(
    String cameraSourceId, {
    required String presetId,
  }) async {
    await _sendPtzOrThrow(
      method: 'POST',
      path:
          '/api/mobile/v1/cameras/${Uri.encodeComponent(cameraSourceId)}/ptz/preset',
      contentType: 'application/json',
      jsonBody: {'preset_id': presetId},
    );
  }

  /// `POST /api/mobile/v1/cameras/:id/ptz/release`.
  Future<void> ptzRelease(String cameraSourceId) async {
    await _sendPtzOrThrow(
      method: 'POST',
      path:
          '/api/mobile/v1/cameras/${Uri.encodeComponent(cameraSourceId)}/ptz/release',
      contentType: 'application/json',
      jsonBody: const <String, Object?>{},
    );
  }

  Future<MobileHttpResponse> _sendPtzOrThrow({
    required String method,
    required String path,
    String? contentType,
    Object? jsonBody,
  }) async {
    final MobileHttpResponse response;
    try {
      response = await _sendAuthorized(
        method: method,
        path: path,
        contentType: contentType,
        jsonBody: jsonBody,
      );
    } on MobileHttpException catch (error) {
      throw _mapHttpException(error);
    }
    if (response.statusCode == 404) {
      throw const CameraApiException(
        code: 'ptz_route_missing',
        statusCode: 404,
        userMessage:
            'PTZ control from the phone needs a ServiceRadar server update.',
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _mapErrorResponse(response);
    }
    return response;
  }

  Future<MobileHttpResponse> _sendJsonOrThrow({
    required String method,
    required String path,
    Map<String, String>? query,
    String? contentType,
    Object? jsonBody,
  }) async {
    final MobileHttpResponse response;
    try {
      response = await _sendAuthorized(
        method: method,
        path: path,
        query: query,
        contentType: contentType,
        jsonBody: jsonBody,
      );
    } on MobileHttpException catch (error) {
      throw _mapHttpException(error);
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _mapErrorResponse(response);
    }
    return response;
  }

  Map<String, Object?>? _decodeJsonMap(Uint8List bytes) {
    try {
      return asJsonMap(jsonDecode(utf8.decode(bytes)));
    } on FormatException {
      return null;
    }
  }

  CameraApiException _mapHttpException(MobileHttpException error) {
    final status = error.statusCode;
    final code = switch (error.kind) {
      MobileHttpErrorKind.offline => 'offline',
      MobileHttpErrorKind.timeout => 'timeout',
      MobileHttpErrorKind.untrustedCertificate => 'untrusted_certificate',
      MobileHttpErrorKind.responseTooLarge => 'response_too_large',
      MobileHttpErrorKind.invalidResponse => 'invalid_response',
      MobileHttpErrorKind.httpStatus =>
        status == 401
            ? 'unauthorized'
            : status == 403
            ? 'forbidden'
            : status == 429
            ? 'rate_limited'
            : 'http_error',
    };
    return CameraApiException(
      code: code,
      statusCode: status,
      userMessage: error.userMessage,
      retryAfter: error.retryAfter,
    );
  }

  CameraApiException _mapErrorResponse(MobileHttpResponse response) {
    final map = _decodeJsonMap(response.bodyBytes);
    final rawCode = asString(map?['error']) ?? 'http_${response.statusCode}';
    final retryAfter = parseRetryAfter(
      response.header('retry-after'),
      now: _now(),
    );

    final userMessage = switch (rawCode) {
      'camera_retired' => 'This camera was removed and cannot be played live.',
      'camera_unavailable' => 'This camera is currently unavailable.',
      'agent_offline' => 'The recorder for this camera is offline.',
      'live_budget_exhausted' =>
        'All live camera slots are currently in use. Try again shortly.',
      'relay_session_unavailable' =>
        'Live video could not be started for this camera.',
      'relay_session_activating' => 'Live session is still starting.',
      'relay_session_not_found' => 'Live session is no longer active.',
      'viewer_session_not_found' => 'Viewer session is no longer active.',
      'webrtc_unavailable' => 'Live WebRTC playback is unavailable.',
      'archive_playback_not_available' =>
        'Archive playback is not available on this installation.',
      'recording_not_found' => 'No recording is available for this window.',
      'recording_unavailable' => 'This recording is currently unavailable.',
      'recording_integrity_failed' =>
        'This recording failed integrity verification.',
      'playback_capacity_exhausted' =>
        'Playback capacity is full. Please try again shortly.',
      'ptz_unsupported' => 'This camera does not support PTZ control.',
      'ptz_busy' || 'ptz_controlled_by_other' =>
        'Another operator is controlling this camera.',
      'ptz_route_missing' =>
        'PTZ control from the phone needs a ServiceRadar server update.',
      'unauthorized' => 'Your session is no longer valid.',
      'forbidden' => 'You do not have permission for this camera.',
      _ =>
        response.statusCode == 403
            ? 'You do not have permission for this camera.'
            : response.statusCode == 404
            ? 'The requested camera resource was not found.'
            : response.statusCode == 429
            ? 'Too many requests. Please wait a moment.'
            : 'Camera request failed (${response.statusCode}).',
    };

    return CameraApiException(
      code: rawCode,
      statusCode: response.statusCode,
      userMessage: userMessage,
      retryAfter: retryAfter,
    );
  }
}
