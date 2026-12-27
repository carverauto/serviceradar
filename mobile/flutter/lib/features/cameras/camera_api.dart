import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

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
const int kCameraIdBatchSize = 50;

class CameraApi {
  CameraApi({
    required this.api,
    required this.httpClient,
    required this.baseUri,
    required this.auth,
    this._requestGate,
    this.loadDiskCache,
    this.saveDiskCache,
    this.clearDiskCache,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  static const Duration _fleetCacheTtl = Duration(seconds: 60);

  final ServiceRadarApi api;
  final MobileHttpClient httpClient;
  final Uri baseUri;
  final ApiAuth auth;
  final Future<T> Function<T>(Future<T> Function() action)? _requestGate;
  final Future<({Map<String, Object?> snapshot, DateTime cachedAt})?>
  Function()?
  loadDiskCache;
  final Future<void> Function(Map<String, Object?> snapshot, DateTime cachedAt)?
  saveDiskCache;
  final Future<void> Function()? clearDiskCache;
  final DateTime Function() _now;

  /// In-memory stale-while-revalidate cache of the latest fleet summary.
  CameraFleetSnapshot? cachedFleet;
  DateTime? cachedFleetAt;
  Future<CameraFleetSnapshot>? _inFlightFleet;
  int _cacheGeneration = 0;
  final ValueNotifier<CameraFleetSnapshot?> _fleetNotifier =
      ValueNotifier<CameraFleetSnapshot?>(null);

  /// Emits whenever [cachedFleet] is hydrated, refreshed, or cleared.
  ValueListenable<CameraFleetSnapshot?> get fleetListenable => _fleetNotifier;

  /// Clears the cached fleet summary (used on sign-out or hard reset).
  void clearFleetCache() {
    _cacheGeneration++;
    cachedFleet = null;
    cachedFleetAt = null;
    _inFlightFleet = null;
    _fleetNotifier.value = null;
  }

  void _evictFleetCache() {
    clearFleetCache();
    final clear = clearDiskCache;
    if (clear != null) unawaited(clear().catchError((Object _) {}));
  }

  /// Populates [cachedFleet] from [loadDiskCache] when empty.
  Future<void> hydrateFleetFromDisk() async {
    final loader = loadDiskCache;
    if (cachedFleet != null || loader == null) return;
    final gen = _cacheGeneration;
    ({Map<String, Object?> snapshot, DateTime cachedAt})? entry;
    try {
      entry = await loader();
    } on Object {
      return;
    }
    if (entry == null || gen != _cacheGeneration || cachedFleet != null) {
      return;
    }
    final snapshot = CameraFleetSnapshot.fromCacheJson(entry.snapshot);
    if (snapshot == null) return;
    cachedFleet = snapshot;
    cachedFleetAt = entry.cachedAt.toUtc();
    _fleetNotifier.value = snapshot;
  }

  /// Hydrates cached fleet data from disk immediately and quietly refreshes in
  /// the background when missing or older than [_fleetCacheTtl].
  Future<void> warmFleetCache() async {
    await hydrateFleetFromDisk();
    final cachedAt = cachedFleetAt;
    final age = cachedAt == null
        ? null
        : _now().toUtc().difference(cachedAt.toUtc());
    final isFresh =
        cachedFleet != null &&
        age != null &&
        !age.isNegative &&
        age < _fleetCacheTtl;
    if (isFresh) return;
    try {
      await loadCameraFleetSummary();
    } on Object {
      // Best-effort startup prefetch: swallow errors quietly.
    }
  }

  Future<void> _persistFleet(
    CameraFleetSnapshot snapshot,
    DateTime cachedAt,
  ) async {
    final saver = saveDiskCache;
    if (saver == null) return;
    try {
      await saver(snapshot.toCacheJson(), cachedAt);
    } on Object {
      // Best-effort persistence: ignore cache write failures.
    }
  }

  void _commitFleetCache(CameraFleetSnapshot snapshot, DateTime now, int gen) {
    if (gen != _cacheGeneration) return;
    cachedFleet = snapshot;
    cachedFleetAt = now;
    _fleetNotifier.value = snapshot;
    unawaited(_persistFleet(snapshot, now));
  }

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

  /// Loads a server-side camera fleet summary using SRQL `stats:` queries
  /// (`availability_status`, `region`, `vendor`, `model`) plus a bounded
  /// recent-motion query (`limit:12`).
  ///
  /// Phase 1 runs `totals`, a bounded 50-camera sample list, and recent motion
  /// in parallel so small fleets (`<= 25`) finish in a single round-trip.
  /// Large fleets (`> 25`) follow up with parallel grouped stats queries that
  /// page through every group.
  ///
  /// Concurrent callers share the same in-flight request. A failed totals,
  /// sample, or grouping query fails the whole load so callers keep their
  /// last good snapshot; only recent motion degrades to an empty strip.
  Future<CameraFleetSnapshot> loadCameraFleetSummary() {
    final existing = _inFlightFleet;
    if (existing != null) return existing;
    final gen = _cacheGeneration;
    late final Future<CameraFleetSnapshot> future;
    future = _fetchCameraFleetSummary(gen).whenComplete(() {
      if (identical(_inFlightFleet, future)) {
        _inFlightFleet = null;
      }
    });
    _inFlightFleet = future;
    return future;
  }

  Future<CameraFleetSnapshot> _fetchCameraFleetSummary(int gen) async {
    final now = _now().toUtc();
    const totalsQuery =
        'in:camera_sources stats:"count() as cameras by availability_status" '
        'limit:50';
    const sampleQuery =
        'in:camera_sources sort:display_name:asc,id:asc '
        'limit:$kMaxCachedSampleCameras';
    const motionQuery =
        'in:camera_sources last_event_type:"motion" '
        'sort:last_event_at:desc limit:$kMaxRecentMotionCameras';

    Future<({List<Map<String, Object?>>? rows, Object? error})> attempt(
      Future<List<Map<String, Object?>>> Function() load,
    ) async {
      try {
        return (rows: await load(), error: null);
      } on Object catch (error) {
        return (rows: null, error: error);
      }
    }

    final (totalsResult, sampleResult, motionResult) = await (
      attempt(() => _runSrqlRows(totalsQuery, limit: 50)),
      attempt(() => _runSrqlRows(sampleQuery, limit: kMaxCachedSampleCameras)),
      attempt(() => _runSrqlRows(motionQuery, limit: kMaxRecentMotionCameras)),
    ).wait;

    final totalRows = _requireRows(totalsResult);
    _throwIfAccessDenied(sampleResult);
    _throwIfAccessDenied(motionResult);

    var online = 0;
    var offline = 0;
    var unknown = 0;
    for (final row in totalRows) {
      final count = asInt(row['cameras']);
      if (count == null || count <= 0) continue;
      final status = asString(row['availability_status']);
      if (isCameraOnlineStatus(status)) {
        online += count;
      } else if (isCameraOfflineStatus(status)) {
        offline += count;
      } else {
        unknown += count;
      }
    }
    final total = online + offline + unknown;

    final motionCameras = _toCameraPage(
      motionResult.rows ?? const <Map<String, Object?>>[],
      null,
    ).cameras.take(kMaxRecentMotionCameras).toList(growable: false);

    if (total <= kSmallCameraFleetThreshold) {
      final sampleCameras = _toCameraPage(
        _requireRows(sampleResult),
        null,
      ).cameras;
      final vendorGroups = CameraFleetSnapshot.vendorGroupsFromCameras(
        sampleCameras,
      );
      final snapshot = CameraFleetSnapshot(
        totalCount: total,
        onlineCount: online,
        offlineCount: offline,
        unknownCount: unknown,
        asOf: now,
        groups: Map.unmodifiable({CameraGroupBy.vendor: vendorGroups}),
        recentMotion: List.unmodifiable(motionCameras),
        sampleCameras: List.unmodifiable(sampleCameras),
      );
      _commitFleetCache(snapshot, now, gen);
      return snapshot;
    }

    const groupDimensions = [
      CameraGroupBy.region,
      CameraGroupBy.vendor,
      CameraGroupBy.model,
    ];
    final groupResults = await Future.wait([
      for (final groupBy in groupDimensions)
        attempt(
          () => _runSrqlAllRows(
            'in:camera_sources stats:"count() as cameras by '
            '${groupBy.srqlField},availability_status" limit:200',
            pageLimit: 200,
            keyFields: [groupBy.srqlField, 'availability_status'],
          ),
        ),
    ]);
    final groups = <CameraGroupBy, List<CameraGroupSummary>>{
      for (var i = 0; i < groupDimensions.length; i++)
        groupDimensions[i]: CameraGroupSummary.fromStatsRows(
          groupDimensions[i],
          _requireRows(groupResults[i]),
        ),
    };

    final snapshot = CameraFleetSnapshot(
      totalCount: total,
      onlineCount: online,
      offlineCount: offline,
      unknownCount: unknown,
      asOf: now,
      groups: Map.unmodifiable(groups),
      recentMotion: List.unmodifiable(motionCameras),
      sampleCameras: const <CameraSource>[],
    );
    _commitFleetCache(snapshot, now, gen);
    return snapshot;
  }

  void _throwIfAccessDenied(
    ({List<Map<String, Object?>>? rows, Object? error}) result,
  ) {
    final error = result.error;
    if (error is MobileHttpException && error.isAccessDenied) {
      throw _mapHttpException(error);
    }
  }

  Future<T> _runSrql<T>(Future<T> Function(String token) request) async {
    try {
      return await auth.run(request);
    } on MobileHttpException catch (error) {
      if (error.isAccessDenied) _evictFleetCache();
      rethrow;
    }
  }

  List<Map<String, Object?>> _requireRows(
    ({List<Map<String, Object?>>? rows, Object? error}) result,
  ) {
    final error = result.error;
    if (error is MobileHttpException) throw _mapHttpException(error);
    if (error != null) throw error;
    return result.rows!;
  }

  /// Queries a single camera group (`region`, `vendor`, or `model`) with
  /// optional availability and search filters plus cursor pagination.
  ///
  /// A null or blank [rawKey] with a non-null [groupBy] selects the cameras
  /// with no value for that field (the "unassigned" group); a null [groupBy]
  /// queries the whole fleet.
  Future<CameraPage> listCamerasByGroup(
    CameraGroupBy? groupBy,
    String? rawKey, {
    String? availability,
    String? search,
    String? cursor,
    int limit = 50,
  }) async {
    final clampedLimit = limit.clamp(1, 200);
    final parts = <String>['in:camera_sources'];
    if (groupBy != null) {
      final trimmedKey = rawKey?.trim();
      parts.add(
        trimmedKey != null && trimmedKey.isNotEmpty
            ? '${groupBy.srqlField}:${srqlQuote(trimmedKey)}'
            : '!${groupBy.srqlField}:%_%',
      );
    }
    final trimmedSearch = search?.trim();
    if (trimmedSearch != null && trimmedSearch.isNotEmpty) {
      parts.add('display_name:${srqlQuote('%$trimmedSearch%')}');
    }
    final availabilityPredicate = _availabilityPredicate(availability);
    if (availabilityPredicate != null) parts.add(availabilityPredicate);
    parts.add('sort:display_name:asc,id:asc');
    parts.add('limit:$clampedLimit');
    return _runCameraPage(parts.join(' '), cursor: cursor, limit: clampedLimit);
  }

  String? _availabilityPredicate(String? availability) {
    final trimmed = availability?.trim();
    if (trimmed == null || trimmed.isEmpty) return null;
    final statuses = cameraStatusesForAvailability(trimmed);
    return 'availability_status:(${statuses.map(srqlQuote).join(',')})';
  }

  Future<CameraPage> _runCameraPage(
    String query, {
    String? cursor,
    required int limit,
  }) async {
    try {
      final result = await _runSrql(
        (token) => api.runSrqlQuery(
          baseUri: baseUri,
          accessToken: token,
          query: query,
          cursor: cursor,
          limit: limit,
        ),
      );
      return _toCameraPage(result.results, result.pagination.nextCursor);
    } on MobileHttpException catch (error) {
      throw _mapHttpException(error);
    }
  }

  /// Fetches cameras by ID in bounded batches (used to populate the pinned
  /// strip in large fleets without downloading all cameras).
  Future<List<CameraSource>> fetchCamerasByIds(Set<String> ids) async {
    final wanted = ids
        .map((id) => id.trim())
        .where((id) => id.isNotEmpty)
        .toSet()
        .toList(growable: false);
    if (wanted.isEmpty) return const <CameraSource>[];
    final batches = <List<String>>[
      for (var i = 0; i < wanted.length; i += kCameraIdBatchSize)
        wanted.sublist(
          i,
          i + kCameraIdBatchSize > wanted.length
              ? wanted.length
              : i + kCameraIdBatchSize,
        ),
    ];
    try {
      final pages = await Future.wait([
        for (final batch in batches)
          _runSrqlRows(
            'in:camera_sources id:${srqlValueList(batch)} '
            'limit:${batch.length}',
            limit: batch.length,
          ),
      ]);
      return [for (final rows in pages) ..._toCameraPage(rows, null).cameras];
    } on MobileHttpException catch (error) {
      throw _mapHttpException(error);
    }
  }

  Future<List<Map<String, Object?>>> _runSrqlRows(
    String query, {
    required int limit,
  }) async {
    final result = await _runSrql(
      (token) => api.runSrqlQuery(
        baseUri: baseUri,
        accessToken: token,
        query: query,
        limit: limit,
      ),
    );
    return result.results;
  }

  Future<List<Map<String, Object?>>> _runSrqlAllRows(
    String query, {
    required int pageLimit,
    required List<String> keyFields,
  }) {
    return _runSrql(
      (token) => api.queryAllPages(
        baseUri: baseUri,
        accessToken: token,
        query: query,
        keyOf: (row) => keyFields.map((f) => '${row[f]}').join('\u0000'),
        maxPages: 50,
        limit: pageLimit,
      ),
    );
  }

  /// Queries `in:camera_sources` via SRQL with safe quoting.
  Future<CameraPage> listCameras({
    String? search,
    String? availability,
    String? vendor,
    String? cursor,
    int limit = 50,
  }) {
    final clampedLimit = limit.clamp(1, 200);
    final parts = <String>['in:camera_sources'];
    final trimmedSearch = search?.trim();
    if (trimmedSearch != null && trimmedSearch.isNotEmpty) {
      parts.add('display_name:${srqlQuote('%$trimmedSearch%')}');
    }
    final availabilityPredicate = _availabilityPredicate(availability);
    if (availabilityPredicate != null) parts.add(availabilityPredicate);
    final trimmedVendor = vendor?.trim();
    if (trimmedVendor != null && trimmedVendor.isNotEmpty) {
      parts.add('vendor:${srqlQuote(trimmedVendor)}');
    }
    parts.add('sort:display_name:asc,id:asc');
    parts.add('limit:$clampedLimit');
    return _runCameraPage(parts.join(' '), cursor: cursor, limit: clampedLimit);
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

  /// `POST /api/camera-relay-sessions`.
  Future<CameraRelaySession> openRelaySession(
    String cameraSourceId, {
    int? tileWidth,
    int? tileHeight,
    String? streamProfileId,
    bool includeWebRtcOffer = false,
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
      if (includeWebRtcOffer) 'include_webrtc_offer': true,
    };

    MobileHttpResponse response = await _sendRelayOpen(primaryBody);
    if (response.statusCode == 400 && hasTile && hasProfile) {
      response = await _sendRelayOpen({
        'camera_source_id': cameraSourceId,
        'stream_profile_id': streamProfileId,
        if (includeWebRtcOffer) 'include_webrtc_offer': true,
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
  /// Returns the latest signaling snapshot if the server included one so the
  /// caller can apply trickled `remote_ice_candidates` without waiting for the
  /// next poll tick.
  Future<CameraWebRtcSession?> addWebRtcCandidates(
    String relaySessionId,
    String viewerSessionId,
    List<CameraIceCandidate> candidates,
  ) async {
    if (candidates.isEmpty) return null;
    final path =
        '/api/camera-relay-sessions/${Uri.encodeComponent(relaySessionId)}'
        '/webrtc/session/${Uri.encodeComponent(viewerSessionId)}/candidates';

    CameraWebRtcSession? latestSession;
    for (var i = 0; i < candidates.length; i += maxIceCandidateBatchSize) {
      final end = (i + maxIceCandidateBatchSize).clamp(0, candidates.length);
      final chunk = candidates.sublist(i, end);
      final body = chunk.length == 1
          ? <String, Object?>{'candidate': chunk.first.toJson()}
          : <String, Object?>{
              'candidates': chunk.map((c) => c.toJson()).toList(),
            };
      final response = await _sendJsonOrThrow(
        method: 'POST',
        path: path,
        contentType: 'application/json',
        jsonBody: body,
      );
      final map = _decodeJsonMap(response.bodyBytes);
      if (map != null) {
        latestSession = CameraWebRtcSession.fromJson(
          map,
          fallbackRelaySessionId: relaySessionId,
          fallbackViewerSessionId: viewerSessionId,
        );
      }
    }
    return latestSession;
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

  /// `GET /api/cameras/:id/timeline/clips`.
  ///
  /// Throws [CameraApiException] with `code: 'route_not_found'` and
  /// `statusCode: 404` on older servers so callers can fall back to raw blocks.
  Future<CameraEventClipsPage> fetchTimelineClips(
    String cameraSourceId, {
    required int fromUs,
    required int toUs,
    String? streamProfileId,
    CameraDetectionMode mode = CameraDetectionMode.all,
    CameraDetectionCategory category = CameraDetectionCategory.all,
    int? minConfidence,
    Iterable<String>? mutedSources,
    Iterable<String>? mutedLabels,
    int? minSeverity,
    int page = 1,
    int perPage = 24,
  }) async {
    final sortedMutedSources =
        (mutedSources ?? const <String>[])
            .map((s) => s.trim())
            .where((s) => s.isNotEmpty)
            .toSet()
            .toList()
          ..sort();
    final sortedMutedLabels =
        (mutedLabels ?? const <String>[])
            .map((s) => s.trim())
            .where((s) => s.isNotEmpty)
            .toSet()
            .toList()
          ..sort();
    final query = <String, String>{
      'from_us': '$fromUs',
      'to_us': '$toUs',
      'mode': mode.wireName,
      'category': category.wireName,
      'page': '${page < 1 ? 1 : page}',
      'per_page': '${perPage.clamp(1, 48)}',
      if (streamProfileId != null && streamProfileId.isNotEmpty)
        'stream_profile_id': streamProfileId,
      if (minConfidence != null)
        'min_confidence': '${minConfidence.clamp(0, 100)}',
      if (sortedMutedSources.isNotEmpty)
        'muted_sources': sortedMutedSources.join(','),
      if (sortedMutedLabels.isNotEmpty)
        'muted_labels': sortedMutedLabels.join(','),
      if (minSeverity != null && minSeverity > 0)
        'min_severity': '$minSeverity',
    };
    final MobileHttpResponse response;
    try {
      response = await _sendAuthorized(
        method: 'GET',
        path:
            '/api/cameras/${Uri.encodeComponent(cameraSourceId)}/timeline/clips',
        query: query,
      );
    } on MobileHttpException catch (error) {
      throw _mapHttpException(error);
    }
    if (response.statusCode == 404) {
      throw const CameraApiException(
        code: 'route_not_found',
        statusCode: 404,
        userMessage: 'Detection clips are not available on this server.',
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _mapErrorResponse(response);
    }
    final map = _decodeJsonMap(response.bodyBytes);
    if (map == null) {
      throw const CameraApiException(
        code: 'invalid_response',
        userMessage: 'Event clips could not be read.',
      );
    }
    return CameraEventClipsPage.fromJson(map);
  }

  /// `GET /api/cameras/:id/timeline/overlays`.
  ///
  /// Returns `vantageAvailable: false` with empty detections cleanly on 404 or
  /// 503 so video playback is never blocked.
  Future<CameraTimelineOverlaysResult> fetchTimelineOverlays(
    String cameraSourceId, {
    required int fromUs,
    required int toUs,
    String? streamProfileId,
    String? highlightFrameId,
    int? minConfidence,
  }) async {
    final query = <String, String>{
      'from_us': '$fromUs',
      'to_us': '$toUs',
      if (streamProfileId != null && streamProfileId.isNotEmpty)
        'stream_profile_id': streamProfileId,
      if (highlightFrameId != null && highlightFrameId.isNotEmpty)
        'highlight_frame_id': highlightFrameId,
      if (minConfidence != null)
        'min_confidence': '${minConfidence.clamp(0, 100)}',
    };
    final MobileHttpResponse response;
    try {
      response = await _sendAuthorized(
        method: 'GET',
        path:
            '/api/cameras/${Uri.encodeComponent(cameraSourceId)}/timeline/overlays',
        query: query,
      );
    } on MobileHttpException catch (error) {
      if (error.statusCode == 404 || error.statusCode == 503) {
        return const CameraTimelineOverlaysResult(
          vantageAvailable: false,
          detections: [],
        );
      }
      throw _mapHttpException(error);
    }
    if (response.statusCode == 404 || response.statusCode == 503) {
      return const CameraTimelineOverlaysResult(
        vantageAvailable: false,
        detections: [],
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _mapErrorResponse(response);
    }
    final map = _decodeJsonMap(response.bodyBytes);
    if (map == null) {
      return const CameraTimelineOverlaysResult(
        vantageAvailable: false,
        detections: [],
      );
    }
    return CameraTimelineOverlaysResult.fromJson(map);
  }

  /// `GET /api/cameras/search`.
  Future<CameraSemanticSearchResult> searchClips({
    required String query,
    String? cameraSourceId,
    int? fromUs,
    int? toUs,
    String? objectClass,
    String? color,
    int limit = 20,
  }) async {
    final trimmedQuery = query.trim();
    final trimmedClass = objectClass?.trim().toLowerCase();
    final trimmedColor = color?.trim().toLowerCase();
    final params = <String, String>{
      'q': trimmedQuery,
      'limit': '${limit.clamp(1, 50)}',
      if (cameraSourceId != null && cameraSourceId.isNotEmpty)
        'camera_source_id': cameraSourceId,
      if (fromUs != null) 'from_us': '$fromUs',
      if (toUs != null) 'to_us': '$toUs',
      if (trimmedClass != null &&
          trimmedClass.isNotEmpty &&
          trimmedClass != 'all')
        'object_class': trimmedClass,
      if (trimmedColor != null &&
          trimmedColor.isNotEmpty &&
          trimmedColor != 'all')
        'color': trimmedColor,
    };
    final MobileHttpResponse response;
    try {
      response = await _sendAuthorized(
        method: 'GET',
        path: '/api/cameras/search',
        query: params,
      );
    } on MobileHttpException catch (error) {
      throw _mapHttpException(error);
    }
    if (response.statusCode == 503) {
      final retryAfter = parseRetryAfter(
        response.header('retry-after'),
        now: _now(),
      );
      throw CameraApiException(
        code: 'search_unavailable',
        statusCode: 503,
        userMessage: 'Visual search workers are currently unavailable.',
        retryAfter: retryAfter,
      );
    }
    if (response.statusCode == 403) {
      throw const CameraApiException(
        code: 'forbidden',
        statusCode: 403,
        userMessage: 'You do not have permission for this camera.',
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _mapErrorResponse(response);
    }
    final map = _decodeJsonMap(response.bodyBytes);
    if (map == null) {
      throw const CameraApiException(
        code: 'invalid_response',
        userMessage: 'Search results could not be read.',
      );
    }
    return CameraSemanticSearchResult.fromJson(map);
  }

  /// `GET /api/cameras/:id/timeline/thumbnails/block/:blockId.jpg`.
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
            '/timeline/thumbnails/block/${Uri.encodeComponent(blockId)}.jpg',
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
    if (response.statusCode == 404 &&
        asString(_decodeJsonMap(response.bodyBytes)?['error']) == null) {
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
      'preset_not_found' => 'This PTZ preset no longer exists.',
      'session_closed' => 'PTZ control session is no longer active.',
      'search_embedder_unavailable' ||
      'semantic_search_unavailable' ||
      'search_unavailable' =>
        'Visual search workers are currently unavailable.',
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
