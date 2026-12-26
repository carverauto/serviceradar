import 'dart:typed_data';

import '../../core/models/json_helpers.dart';

/// A camera stream profile advertised by a camera source.
class CameraStreamProfile {
  const CameraStreamProfile({
    required this.id,
    this.profileName,
    this.codecHint,
    this.containerHint,
    this.rtspTransport,
    this.vendorProfileId,
    this.lastSeenAt,
  });

  final String id;
  final String? profileName;
  final String? codecHint;
  final String? containerHint;
  final String? rtspTransport;
  final String? vendorProfileId;
  final DateTime? lastSeenAt;

  factory CameraStreamProfile.fromJson(Map<String, Object?> json) {
    return CameraStreamProfile(
      id: asStringOrEmpty(json['id']),
      profileName: asString(json['profile_name']) ?? asString(json['name']),
      codecHint: asString(json['codec_hint']) ?? asString(json['codec']),
      containerHint:
          asString(json['container_hint']) ?? asString(json['container']),
      rtspTransport: asString(json['rtsp_transport']),
      vendorProfileId: asString(json['vendor_profile_id']),
      lastSeenAt: asDateTime(json['last_seen_at']),
    );
  }

  Map<String, Object?> toCacheJson() => <String, Object?>{
    'id': id,
    if (profileName != null) 'profile_name': profileName,
    if (codecHint != null) 'codec_hint': codecHint,
    if (containerHint != null) 'container_hint': containerHint,
    if (rtspTransport != null) 'rtsp_transport': rtspTransport,
    if (vendorProfileId != null) 'vendor_profile_id': vendorProfileId,
    if (lastSeenAt != null)
      'last_seen_at': lastSeenAt!.toUtc().toIso8601String(),
  };

  String get _effectiveRawName {
    final name = profileName?.trim();
    if (name != null && name.isNotEmpty) return name;
    final vendor = vendorProfileId?.trim();
    if (vendor != null && vendor.isNotEmpty) return vendor;
    return '';
  }

  String? get _qualityTier {
    final lower = _effectiveRawName.toLowerCase();
    if (lower.isEmpty) return null;
    if (lower.contains('main') ||
        lower.contains('high') ||
        lower.contains('4k') ||
        lower.contains('2160') ||
        lower.contains('1080') ||
        lower.contains('uhd') ||
        RegExp(r'(^|[^a-z])hd([^a-z]|$)').hasMatch(lower)) {
      return 'High';
    }
    if (lower.contains('sub') ||
        lower.contains('low') ||
        lower.contains('360') ||
        lower.contains('480') ||
        RegExp(r'(^|[^a-z])sd([^a-z]|$)').hasMatch(lower)) {
      return 'Low';
    }
    if (lower.contains('med') ||
        lower.contains('mid') ||
        lower.contains('720') ||
        lower.contains('balanced')) {
      return 'Medium';
    }
    return null;
  }

  /// Short label suitable for quality switcher pills (`High`, `Medium`, `Low`).
  String get shortQualityLabel {
    final tier = _qualityTier;
    if (tier != null) return tier;
    final raw = _effectiveRawName;
    if (raw.isEmpty) return 'Stream';
    return _capitalize(raw);
  }

  /// Human-friendly quality label for profile selection sheets.
  String get displayLabel {
    final raw = _effectiveRawName;
    final tier = _qualityTier;
    if (tier != null) {
      if (raw.toLowerCase() == tier.toLowerCase()) return tier;
      return '$tier · $raw';
    }
    final base = raw.isEmpty ? 'Stream' : _capitalize(raw);
    final codec = codecHint?.trim();
    if (codec != null && codec.isNotEmpty) {
      return '$base · ${codec.toUpperCase()}';
    }
    return base;
  }

  static String _capitalize(String value) {
    final cleaned = value.replaceAll('_', ' ').replaceAll('-', ' ').trim();
    if (cleaned.isEmpty) return value;
    return '${cleaned[0].toUpperCase()}${cleaned.substring(1)}';
  }
}

/// PTZ capabilities reported by a camera source (`pan_tilt`, `zoom`, `presets`).
class CameraPtzCapabilities {
  const CameraPtzCapabilities({
    this.panTilt = false,
    this.zoom = false,
    this.presets = false,
  });

  final bool panTilt;
  final bool zoom;
  final bool presets;

  bool get isSupported => panTilt || zoom || presets;

  Map<String, Object?> toCacheJson() => <String, Object?>{
    'pan_tilt': panTilt,
    'zoom': zoom,
    'presets': presets,
  };

  factory CameraPtzCapabilities.fromJson(Object? json) {
    final map = asJsonMap(json);
    if (map == null) return const CameraPtzCapabilities();
    return CameraPtzCapabilities(
      panTilt: asBool(map['pan_tilt']) ?? false,
      zoom: asBool(map['zoom']) ?? false,
      presets: asBool(map['presets']) ?? false,
    );
  }
}

/// Saved PTZ preset position advertised by a camera.
class CameraPtzPreset {
  const CameraPtzPreset({required this.id, required this.name});

  final String id;
  final String name;

  factory CameraPtzPreset.fromJson(Map<String, Object?> json) {
    final id = asStringOrEmpty(json['id']);
    final name =
        asString(json['name'])?.trim() ?? asString(json['label'])?.trim() ?? id;
    return CameraPtzPreset(id: id, name: name.isEmpty ? id : name);
  }
}

/// Status response from `GET /api/mobile/v1/cameras/:id/ptz`.
class CameraPtzStatus {
  const CameraPtzStatus({
    this.capabilities = const CameraPtzCapabilities(),
    this.presets = const [],
    this.controllerName,
    this.isControlledByMe = false,
    this.supported = false,
  });

  final CameraPtzCapabilities capabilities;
  final List<CameraPtzPreset> presets;
  final String? controllerName;
  final bool isControlledByMe;
  final bool supported;

  factory CameraPtzStatus.fromJson(Map<String, Object?> json) {
    final map = asJsonMap(json['data']) ?? json;
    final capabilities = CameraPtzCapabilities.fromJson(
      map['capabilities'] ?? map['ptz_capabilities'] ?? map['ptz'],
    );
    final presets = <CameraPtzPreset>[];
    for (final raw in asJsonList(map['presets'])) {
      final presetMap = asJsonMap(raw);
      if (presetMap != null) {
        final preset = CameraPtzPreset.fromJson(presetMap);
        if (preset.id.isNotEmpty) presets.add(preset);
      }
    }
    final controllerMap = asJsonMap(map['controller']);
    final controllerName =
        asString(map['controller_name']) ??
        asString(controllerMap?['name']) ??
        asString(controllerMap?['display_name']);
    return CameraPtzStatus(
      capabilities: capabilities,
      presets: List.unmodifiable(presets),
      controllerName: controllerName,
      isControlledByMe:
          asBool(map['is_controlled_by_me']) ??
          asBool(map['controlled_by_me']) ??
          false,
      supported: asBool(map['supported']) ?? capabilities.isSupported,
    );
  }
}

/// Camera inventory record from SRQL `in:camera_sources`.
class CameraSource {
  const CameraSource({
    required this.id,
    required this.displayName,
    this.deviceUid,
    this.vendor,
    this.vendorCameraId,
    this.availabilityStatus,
    this.availabilityReason,
    this.lifecycleState,
    this.site,
    this.lastActivityAt,
    this.lastEventAt,
    this.lastEventType,
    this.updatedAt,
    this.streamProfiles = const [],
    this.ptzCapabilities,
  });

  final String id;
  final String displayName;
  final String? deviceUid;
  final String? vendor;
  final String? vendorCameraId;
  final String? availabilityStatus;
  final String? availabilityReason;
  final String? lifecycleState;
  final String? site;
  final DateTime? lastActivityAt;
  final DateTime? lastEventAt;
  final String? lastEventType;
  final DateTime? updatedAt;
  final List<CameraStreamProfile> streamProfiles;
  final CameraPtzCapabilities? ptzCapabilities;

  bool get supportsPtz => ptzCapabilities?.isSupported ?? false;

  String get effectiveName {
    final trimmed = displayName.trim();
    if (trimmed.isNotEmpty) return trimmed;
    final vendorId = vendorCameraId?.trim();
    if (vendorId != null && vendorId.isNotEmpty) return vendorId;
    final uid = deviceUid?.trim();
    if (uid != null && uid.isNotEmpty) return uid;
    return id;
  }

  bool get isRetired {
    const retiredStates = {'retired', 'removed', 'deleted'};
    final lifecycle = lifecycleState?.trim().toLowerCase();
    final availability = availabilityStatus?.trim().toLowerCase();
    return retiredStates.contains(lifecycle) ||
        retiredStates.contains(availability);
  }

  bool get isOnline {
    if (isRetired) return false;
    const onlineStates = {'available', 'online', 'active', 'healthy'};
    return onlineStates.contains(availabilityStatus?.trim().toLowerCase());
  }

  bool get isOffline {
    if (isRetired) return false;
    const offlineStates = {
      'unavailable',
      'offline',
      'unreachable',
      'down',
      'error',
    };
    return offlineStates.contains(availabilityStatus?.trim().toLowerCase());
  }

  String? get primaryProfileId {
    for (final profile in streamProfiles) {
      if (profile.id.isNotEmpty) return profile.id;
    }
    return null;
  }

  /// Selects the preferred high-quality profile ID matching web's
  /// `CameraMultiview.select_profile_for_quality(profiles, "high")` order
  /// (`high` -> `main` -> `default` -> `medium` -> `low` -> `package` -> other),
  /// so opening a full camera view reuses the continuous recorder's already-open
  /// relay instead of spinning up a second cold RTSP relay.
  String? get preferredHighProfileId {
    CameraStreamProfile? best;
    var bestRank = 999;
    for (final profile in streamProfiles) {
      if (profile.id.isEmpty) continue;
      final label =
          (profile.profileName?.trim().isNotEmpty == true
                  ? profile.profileName!
                  : (profile.vendorProfileId ?? ''))
              .trim()
              .toLowerCase();
      final int rank;
      if (label.contains('high')) {
        rank = 0;
      } else if (label.contains('main') || label == 'default') {
        rank = 1;
      } else if (label.contains('medium') || label.contains('med')) {
        rank = 2;
      } else if (label.contains('low') || label.contains('sub')) {
        rank = 3;
      } else if (label.contains('package')) {
        rank = 4;
      } else {
        rank = 5;
      }
      if (rank < bestRank) {
        bestRank = rank;
        best = profile;
      }
    }
    return best?.id ?? primaryProfileId;
  }

  factory CameraSource.fromJson(Map<String, Object?> json) {
    final profiles = <CameraStreamProfile>[];
    for (final item in asJsonList(json['stream_profiles'])) {
      final map = asJsonMap(item);
      if (map != null) {
        profiles.add(CameraStreamProfile.fromJson(map));
      }
    }

    final tags = asJsonMap(json['tags']);
    final rawPtz = json['ptz_capabilities'] ?? json['ptz'];
    final ptzMap = asJsonMap(rawPtz);
    return CameraSource(
      id: asStringOrEmpty(json['id']),
      displayName: asStringOrEmpty(json['display_name']),
      deviceUid: asString(json['device_uid']),
      vendor: asString(json['vendor']),
      vendorCameraId: asString(json['vendor_camera_id']),
      availabilityStatus: asString(json['availability_status']),
      availabilityReason: asString(json['availability_reason']),
      lifecycleState: asString(json['lifecycle_state']),
      site: asString(json['site']) ?? asString(tags?['site']),
      lastActivityAt: asDateTime(json['last_activity_at']),
      lastEventAt: asDateTime(json['last_event_at']),
      lastEventType: asString(json['last_event_type']),
      updatedAt: asDateTime(json['updated_at']),
      streamProfiles: List.unmodifiable(profiles),
      ptzCapabilities: ptzMap == null
          ? null
          : CameraPtzCapabilities.fromJson(ptzMap),
    );
  }

  Map<String, Object?> toCacheJson() => <String, Object?>{
    'id': id,
    'display_name': displayName,
    if (deviceUid != null) 'device_uid': deviceUid,
    if (vendor != null) 'vendor': vendor,
    if (vendorCameraId != null) 'vendor_camera_id': vendorCameraId,
    if (availabilityStatus != null) 'availability_status': availabilityStatus,
    if (availabilityReason != null) 'availability_reason': availabilityReason,
    if (lifecycleState != null) 'lifecycle_state': lifecycleState,
    if (site != null) 'site': site,
    if (lastActivityAt != null)
      'last_activity_at': lastActivityAt!.toUtc().toIso8601String(),
    if (lastEventAt != null)
      'last_event_at': lastEventAt!.toUtc().toIso8601String(),
    if (lastEventType != null) 'last_event_type': lastEventType,
    if (updatedAt != null) 'updated_at': updatedAt!.toUtc().toIso8601String(),
    if (streamProfiles.isNotEmpty)
      'stream_profiles': [
        for (final profile in streamProfiles) profile.toCacheJson(),
      ],
    if (ptzCapabilities != null)
      'ptz_capabilities': ptzCapabilities!.toCacheJson(),
  };
}

/// Paginated response for [CameraSource] listings.
class CameraPage {
  const CameraPage({required this.cameras, this.nextCursor});

  final List<CameraSource> cameras;
  final String? nextCursor;
}

/// Outcome of requesting a camera still snapshot.
sealed class CameraSnapshotResult {
  const CameraSnapshotResult();
}

final class CameraSnapshotImage extends CameraSnapshotResult {
  const CameraSnapshotImage(this.bytes, {this.capturedAt, this.imageSource});

  final Uint8List bytes;
  final DateTime? capturedAt;
  final String? imageSource;
}

final class CameraSnapshotNotAvailable extends CameraSnapshotResult {
  const CameraSnapshotNotAvailable({
    required this.reason,
    this.availabilityStatus,
    this.retryAfter = const Duration(seconds: 60),
  });

  final String reason;
  final String? availabilityStatus;
  final Duration retryAfter;
}

final class CameraSnapshotRetired extends CameraSnapshotResult {
  const CameraSnapshotRetired(this.message);

  final String message;
}

final class CameraSnapshotError extends CameraSnapshotResult {
  const CameraSnapshotError(
    this.message, {
    this.retryAfter = const Duration(seconds: 30),
  });

  final String message;
  final Duration retryAfter;
}

/// Installation-level concurrency budget for live camera relay sessions.
class CameraLiveBudget {
  const CameraLiveBudget({
    required this.limit,
    required this.inUse,
    required this.available,
  });

  final int limit;
  final int inUse;
  final int available;

  factory CameraLiveBudget.fromJson(Map<String, Object?> json) {
    final map = asJsonMap(json['data']) ?? json;
    final limit = (asInt(map['limit']) ?? 0).clamp(0, 10000);
    final inUse = (asInt(map['in_use']) ?? 0).clamp(0, 10000);
    final parsedAvailable = asInt(map['available']);
    final available = parsedAvailable != null
        ? parsedAvailable.clamp(0, 10000)
        : (limit - inUse).clamp(0, limit);
    return CameraLiveBudget(limit: limit, inUse: inUse, available: available);
  }
}

/// ICE server descriptor returned by relay / WebRTC signaling endpoints.
class CameraIceServer {
  const CameraIceServer({required this.urls, this.username, this.credential});

  final List<String> urls;
  final String? username;
  final String? credential;

  Map<String, Object> toPeerConfigMap() {
    final config = <String, Object>{'urls': urls};
    if (username != null && username!.isNotEmpty) {
      config['username'] = username!;
    }
    if (credential != null && credential!.isNotEmpty) {
      config['credential'] = credential!;
    }
    return config;
  }

  static CameraIceServer? tryFromJson(Object? value) {
    if (value is String) {
      final trimmed = value.trim();
      if (trimmed.isEmpty) return null;
      return CameraIceServer(urls: [trimmed]);
    }
    final map = asJsonMap(value);
    if (map == null) return null;
    final rawUrls = map['urls'];
    final urls = <String>[];
    if (rawUrls is String) {
      final trimmed = rawUrls.trim();
      if (trimmed.isNotEmpty) urls.add(trimmed);
    } else {
      for (final item in asJsonList(rawUrls)) {
        final text = asString(item)?.trim();
        if (text != null && text.isNotEmpty) urls.add(text);
      }
    }
    if (urls.isEmpty) return null;
    return CameraIceServer(
      urls: List.unmodifiable(urls),
      username: asString(map['username']),
      credential: asString(map['credential']),
    );
  }
}

/// WebRTC trickle ICE candidate.
class CameraIceCandidate {
  const CameraIceCandidate({
    required this.candidate,
    this.sdpMid,
    this.sdpMLineIndex,
  });

  final String candidate;
  final String? sdpMid;
  final int? sdpMLineIndex;

  Map<String, Object?> toJson() => {
    'candidate': candidate,
    if (sdpMid != null) 'sdpMid': sdpMid,
    if (sdpMLineIndex != null) 'sdpMLineIndex': sdpMLineIndex,
  };

  static CameraIceCandidate? fromJson(Object? value) {
    if (value is String) {
      final trimmed = value.trim();
      if (trimmed.isEmpty) return null;
      return CameraIceCandidate(candidate: trimmed);
    }
    final map = asJsonMap(value);
    if (map == null) return null;
    final candidate = asString(map['candidate'])?.trim();
    if (candidate == null || candidate.isEmpty) return null;
    return CameraIceCandidate(
      candidate: candidate,
      sdpMid: asString(map['sdpMid']) ?? asString(map['sdp_mid']),
      sdpMLineIndex:
          asInt(map['sdpMLineIndex']) ?? asInt(map['sdp_m_line_index']),
    );
  }
}

/// Active or historical live relay session for a camera source.
class CameraRelaySession {
  const CameraRelaySession({
    required this.id,
    required this.cameraSourceId,
    this.streamProfileId,
    required this.status,
    required this.playbackState,
    required this.webrtcEnabled,
    this.iceServers = const [],
    this.preloadedWebRtcSession,
    this.failureReason,
    this.closeReason,
    this.leaseExpiresAt,
  });

  final String id;
  final String cameraSourceId;
  final String? streamProfileId;
  final String status;

  /// Server playback state: `pending | ready | closing | closed | failed`.
  final String playbackState;
  final bool webrtcEnabled;
  final List<CameraIceServer> iceServers;
  final CameraWebRtcSession? preloadedWebRtcSession;
  final String? failureReason;
  final String? closeReason;
  final DateTime? leaseExpiresAt;

  factory CameraRelaySession.fromJson(Map<String, Object?> json) {
    final map = asJsonMap(json['data']) ?? json;
    final relayId = asStringOrEmpty(map['id']);
    final servers = _parseIceServers(
      map['webrtc_ice_servers'] ?? map['ice_servers'],
    );
    final rawPreloaded = asJsonMap(
      map['webrtc_session'] ?? map['preloaded_webrtc_session'],
    );
    CameraWebRtcSession? preloaded;
    if (rawPreloaded != null) {
      final parsed = CameraWebRtcSession.fromJson(
        rawPreloaded,
        fallbackRelaySessionId: relayId,
      );
      if (parsed.viewerSessionId.isNotEmpty &&
          parsed.offerSdp != null &&
          parsed.offerSdp!.isNotEmpty) {
        preloaded = parsed;
      }
    }
    return CameraRelaySession(
      id: relayId,
      cameraSourceId: asStringOrEmpty(map['camera_source_id']),
      streamProfileId: asString(map['stream_profile_id']),
      status: asString(map['status']) ?? 'unknown',
      playbackState: asString(map['playback_state']) ?? 'pending',
      webrtcEnabled: asBool(map['webrtc_enabled']) ?? false,
      iceServers: servers,
      preloadedWebRtcSession: preloaded,
      failureReason: asString(map['failure_reason']),
      closeReason: asString(map['close_reason']),
      leaseExpiresAt: asDateTime(map['lease_expires_at']),
    );
  }
}

/// Relay-scoped WebRTC viewer signaling session state.
class CameraWebRtcSession {
  const CameraWebRtcSession({
    required this.relaySessionId,
    required this.viewerSessionId,
    this.offerSdp,
    this.iceServers = const [],
    this.remoteIceCandidates = const [],
    this.iceGatheringState,
    this.signalingState,
    this.expiresAt,
  });

  final String relaySessionId;
  final String viewerSessionId;
  final String? offerSdp;
  final List<CameraIceServer> iceServers;
  final List<CameraIceCandidate> remoteIceCandidates;
  final String? iceGatheringState;
  final String? signalingState;
  final DateTime? expiresAt;

  factory CameraWebRtcSession.fromJson(
    Map<String, Object?> json, {
    String fallbackRelaySessionId = '',
    String fallbackViewerSessionId = '',
  }) {
    final map = asJsonMap(json['data']) ?? json;
    final candidates = <CameraIceCandidate>[];
    for (final raw in asJsonList(map['remote_ice_candidates'])) {
      final parsed = CameraIceCandidate.fromJson(raw);
      if (parsed != null) candidates.add(parsed);
    }
    return CameraWebRtcSession(
      relaySessionId:
          asString(map['relay_session_id']) ?? fallbackRelaySessionId,
      viewerSessionId:
          asString(map['viewer_session_id']) ?? fallbackViewerSessionId,
      offerSdp: asString(map['offer_sdp']),
      iceServers: _parseIceServers(map['ice_servers']),
      remoteIceCandidates: List.unmodifiable(candidates),
      iceGatheringState: asString(map['ice_gathering_state']),
      signalingState: asString(map['signaling_state']),
      expiresAt: asDateTime(map['expires_at']),
    );
  }
}

/// Recorded video block on a camera timeline.
class CameraTimelineBlock {
  const CameraTimelineBlock({
    required this.id,
    this.entryId,
    this.recordingBlockId,
    required this.cameraSourceId,
    this.streamProfileId,
    required this.timelineStartUs,
    required this.timelineEndUs,
    required this.playable,
    this.provisional = false,
    this.reanchored = false,
    this.copyState = 'unknown',
  });

  final String id;
  final String? entryId;
  final String? recordingBlockId;
  final String cameraSourceId;
  final String? streamProfileId;
  final int timelineStartUs;
  final int timelineEndUs;
  final bool playable;
  final bool provisional;
  final bool reanchored;
  final String copyState;

  DateTime get startAt =>
      DateTime.fromMicrosecondsSinceEpoch(timelineStartUs, isUtc: true);

  DateTime get endAt =>
      DateTime.fromMicrosecondsSinceEpoch(timelineEndUs, isUtc: true);

  Duration get duration {
    final spanUs = timelineEndUs - timelineStartUs;
    return Duration(microseconds: spanUs < 0 ? 0 : spanUs);
  }

  factory CameraTimelineBlock.fromJson(Map<String, Object?> json) {
    return CameraTimelineBlock(
      id: asStringOrEmpty(json['id']),
      entryId: asString(json['entry_id']),
      recordingBlockId: asString(json['recording_block_id']),
      cameraSourceId: asStringOrEmpty(json['camera_source_id']),
      streamProfileId: asString(json['stream_profile_id']),
      timelineStartUs: asInt(json['timeline_start_us']) ?? 0,
      timelineEndUs: asInt(json['timeline_end_us']) ?? 0,
      playable: asBool(json['playable?']) ?? asBool(json['playable']) ?? false,
      provisional:
          asBool(json['provisional?']) ?? asBool(json['provisional']) ?? false,
      reanchored:
          asBool(json['reanchored?']) ?? asBool(json['reanchored']) ?? false,
      copyState: asString(json['copy_state']) ?? 'unknown',
    );
  }
}

/// Recorded timeline gap interval.
class CameraTimelineGap {
  const CameraTimelineGap({
    required this.id,
    required this.startUs,
    required this.endUs,
    this.reason,
    this.isOpen = false,
  });

  final String id;
  final int startUs;
  final int endUs;
  final String? reason;
  final bool isOpen;

  DateTime get startAt =>
      DateTime.fromMicrosecondsSinceEpoch(startUs, isUtc: true);

  DateTime get endAt => DateTime.fromMicrosecondsSinceEpoch(endUs, isUtc: true);

  Duration get duration {
    final spanUs = endUs - startUs;
    return Duration(microseconds: spanUs < 0 ? 0 : spanUs);
  }

  String get humanReason => switch (reason?.trim().toLowerCase()) {
    'quarantined' => 'Recording quarantined',
    'retention_deleted' || 'deleted_by_retention' => 'Removed by retention',
    'camera_offline' || 'offline' => 'Camera offline',
    'agent_offline' => 'Recorder offline',
    'storage_unavailable' => 'Storage unavailable',
    'clock_discontinuity' || 'reanchored' => 'Clock changed',
    'not_scheduled' || 'unscheduled' => 'Not scheduled to record',
    null || '' => isOpen ? 'Gap in progress' : 'No recording',
    final other => other.replaceAll('_', ' '),
  };

  factory CameraTimelineGap.fromJson(Map<String, Object?> json) {
    final startUs = asInt(json['start_us']) ?? 0;
    final endUs =
        asInt(json['end_us']) ?? asInt(json['effective_end_us']) ?? startUs;
    return CameraTimelineGap(
      id: asStringOrEmpty(json['id']),
      startUs: startUs,
      endUs: endUs,
      reason: asString(json['reason']),
      isOpen: asBool(json['open?']) ?? asBool(json['open']) ?? false,
    );
  }
}

/// Aggregated timeline bucket for compact scrub bars.
class CameraTimelineBucket {
  const CameraTimelineBucket({
    required this.index,
    required this.startUs,
    required this.endUs,
    required this.state,
    this.states = const [],
    this.blockCount = 0,
    this.gapCount = 0,
    this.gapReasons = const [],
  });

  final int index;
  final int startUs;
  final int endUs;
  final String state;
  final List<String> states;
  final int blockCount;
  final int gapCount;
  final List<String> gapReasons;

  factory CameraTimelineBucket.fromJson(Map<String, Object?> json) {
    return CameraTimelineBucket(
      index: asInt(json['index']) ?? 0,
      startUs: asInt(json['start_us']) ?? 0,
      endUs: asInt(json['end_us']) ?? 0,
      state: asString(json['state']) ?? 'empty',
      states: asStringList(json['states']),
      blockCount: asInt(json['block_count']) ?? 0,
      gapCount: asInt(json['gap_count']) ?? 0,
      gapReasons: asStringList(json['gap_reasons']),
    );
  }
}

/// Coverage response from `GET /api/cameras/:id/timeline`.
class CameraTimelineCoverage {
  const CameraTimelineCoverage({
    required this.cameraSourceId,
    this.streamProfileId,
    required this.fromUs,
    required this.toUs,
    this.blocks = const [],
    this.gaps = const [],
    this.buckets = const [],
    this.scheduledContinuous = false,
  });

  final String cameraSourceId;
  final String? streamProfileId;
  final int fromUs;
  final int toUs;
  final List<CameraTimelineBlock> blocks;
  final List<CameraTimelineGap> gaps;
  final List<CameraTimelineBucket> buckets;
  final bool scheduledContinuous;

  factory CameraTimelineCoverage.fromJson(Map<String, Object?> json) {
    final map = asJsonMap(json['data']) ?? json;
    final blocks = <CameraTimelineBlock>[];
    for (final raw in asJsonList(map['blocks'])) {
      final blockMap = asJsonMap(raw);
      if (blockMap != null) blocks.add(CameraTimelineBlock.fromJson(blockMap));
    }
    final gaps = <CameraTimelineGap>[];
    for (final raw in asJsonList(map['gaps'])) {
      final gapMap = asJsonMap(raw);
      if (gapMap != null) gaps.add(CameraTimelineGap.fromJson(gapMap));
    }
    final buckets = <CameraTimelineBucket>[];
    for (final raw in asJsonList(map['buckets'])) {
      final bucketMap = asJsonMap(raw);
      if (bucketMap != null) {
        buckets.add(CameraTimelineBucket.fromJson(bucketMap));
      }
    }
    return CameraTimelineCoverage(
      cameraSourceId: asStringOrEmpty(map['camera_source_id']),
      streamProfileId: asString(map['stream_profile_id']),
      fromUs: asInt(map['from_us']) ?? 0,
      toUs: asInt(map['to_us']) ?? 0,
      blocks: List.unmodifiable(blocks),
      gaps: List.unmodifiable(gaps),
      buckets: List.unmodifiable(buckets),
      scheduledContinuous:
          asBool(map['scheduled_continuous?']) ??
          asBool(map['scheduled_continuous']) ??
          false,
    );
  }
}

/// Ticketed HLS playback window from `POST /api/mobile/v1/cameras/:id/playback`.
///
/// [playlistPath] carries a sensitive media ticket and is deliberately omitted
/// from [toString].
class CameraPlaybackWindow {
  const CameraPlaybackWindow({
    required this.playlistPath,
    required this.expiresAt,
    required this.fromUs,
    required this.toUs,
  });

  final String playlistPath;
  final DateTime expiresAt;
  final int fromUs;
  final int toUs;

  Duration get duration {
    final spanUs = toUs - fromUs;
    return Duration(microseconds: spanUs < 0 ? 0 : spanUs);
  }

  /// Resolves [playlistPath] against [baseUri] while refusing cross-origin
  /// redirects or malformed paths.
  Uri? resolvePlaylistUri(Uri baseUri) {
    final trimmed = playlistPath.trim();
    if (trimmed.isEmpty ||
        !trimmed.startsWith('/') ||
        trimmed.startsWith('//') ||
        trimmed.contains('\\')) {
      return null;
    }
    final parsed = Uri.tryParse(trimmed);
    if (parsed == null || parsed.hasScheme || parsed.hasAuthority) return null;

    final basePath = baseUri.path.endsWith('/')
        ? baseUri.path.substring(0, baseUri.path.length - 1)
        : baseUri.path;
    final resolvedPath =
        basePath.isNotEmpty && !parsed.path.startsWith(basePath)
        ? '$basePath${parsed.path}'
        : parsed.path;

    return Uri(
      scheme: baseUri.scheme,
      host: baseUri.host,
      port: baseUri.hasPort ? baseUri.port : null,
      path: resolvedPath,
      query: parsed.hasQuery ? parsed.query : null,
    );
  }

  factory CameraPlaybackWindow.fromJson(Map<String, Object?> json) {
    final map = asJsonMap(json['data']) ?? json;
    return CameraPlaybackWindow(
      playlistPath: asStringOrEmpty(map['playlist_path']),
      expiresAt:
          asDateTime(map['expires_at']) ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      fromUs: asInt(map['from_us']) ?? 0,
      toUs: asInt(map['to_us']) ?? 0,
    );
  }

  @override
  String toString() =>
      'CameraPlaybackWindow(fromUs=$fromUs, toUs=$toUs, expiresAt=${expiresAt.toIso8601String()})';
}

/// Threshold separating small flat camera fleets from large grouped fleets.
const int kSmallCameraFleetThreshold = 25;

/// Maximum recent-motion cameras shown in the large-fleet overview strip.
const int kMaxRecentMotionCameras = 12;

/// Maximum sample cameras persisted in the disk cache for small fleets.
const int kMaxCachedSampleCameras = 50;

/// Formats an integer count with thousands separators (e.g. `8,000`).
String formatCameraCount(int value) {
  final isNegative = value < 0;
  final digits = value.abs().toString();
  final buffer = StringBuffer();
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) {
      buffer.write(',');
    }
    buffer.write(digits[i]);
  }
  return isNegative ? '-${buffer.toString()}' : buffer.toString();
}

/// Returns `true` when [status] represents an online/available camera.
bool isCameraOnlineStatus(String? status) => const {
  'available',
  'online',
  'active',
  'healthy',
}.contains(status?.trim().toLowerCase());

/// Returns `true` when [status] represents an offline/unavailable/missing camera.
bool isCameraOfflineStatus(String? status) => const {
  'unavailable',
  'offline',
  'unreachable',
  'down',
  'error',
  'missing',
}.contains(status?.trim().toLowerCase());

/// Grouping dimensions supported by SRQL `camera_sources` stats queries.
enum CameraGroupBy {
  region('Region', 'region', 'No region'),
  vendor('Vendor', 'vendor', 'Unknown vendor'),
  model('Model', 'model', 'Unknown model');

  const CameraGroupBy(this.label, this.srqlField, this.emptyLabel);
  final String label;
  final String srqlField;
  final String emptyLabel;
}

/// Aggregated camera group summary sorted worst-first (offline desc, total desc).
class CameraGroupSummary {
  const CameraGroupSummary({
    required this.id,
    required this.label,
    required this.groupBy,
    required this.totalCount,
    required this.offlineCount,
    required this.onlineCount,
    required this.unknownCount,
    required this.fraction,
    this.rawKey,
  });

  final String id;
  final String? rawKey;
  final String label;
  final CameraGroupBy groupBy;
  final int totalCount;
  final int offlineCount;
  final int onlineCount;
  final int unknownCount;
  final double fraction;

  /// Aggregates SRQL rows shaped as
  /// `{ "<field>": ..., "availability_status": ..., "cameras": <int> }`
  /// into worst-first sorted [CameraGroupSummary] items.
  static List<CameraGroupSummary> fromStatsRows(
    CameraGroupBy groupBy,
    List<Map<String, Object?>> rows,
  ) {
    final buckets =
        <String, ({String? rawKey, String label, int on, int off, int unk})>{};
    for (final row in rows) {
      final count = asInt(row['cameras']);
      if (count == null || count <= 0) continue;
      final raw = asString(row[groupBy.srqlField])?.trim();
      final hasKey = raw != null && raw.isNotEmpty;
      final id = hasKey ? raw : '__unassigned__';
      final label = hasKey ? raw : groupBy.emptyLabel;
      final status = asString(row['availability_status']);
      final current =
          buckets[id] ??
          (rawKey: hasKey ? raw : null, label: label, on: 0, off: 0, unk: 0);
      if (isCameraOnlineStatus(status)) {
        buckets[id] = (
          rawKey: current.rawKey,
          label: current.label,
          on: current.on + count,
          off: current.off,
          unk: current.unk,
        );
      } else if (isCameraOfflineStatus(status)) {
        buckets[id] = (
          rawKey: current.rawKey,
          label: current.label,
          on: current.on,
          off: current.off + count,
          unk: current.unk,
        );
      } else {
        buckets[id] = (
          rawKey: current.rawKey,
          label: current.label,
          on: current.on,
          off: current.off,
          unk: current.unk + count,
        );
      }
    }

    final unsorted = <CameraGroupSummary>[];
    for (final entry in buckets.entries) {
      final v = entry.value;
      unsorted.add(
        CameraGroupSummary(
          id: entry.key,
          rawKey: v.rawKey,
          label: v.label,
          groupBy: groupBy,
          totalCount: v.on + v.off + v.unk,
          offlineCount: v.off,
          onlineCount: v.on,
          unknownCount: v.unk,
          fraction: 0,
        ),
      );
    }
    return sortWorstFirst(unsorted);
  }

  /// Sorts groups offline-first, then total count desc, then label asc, and
  /// recomputes normalized bar [fraction] values in `[0, 1]`.
  static List<CameraGroupSummary> sortWorstFirst(
    List<CameraGroupSummary> groups,
  ) {
    if (groups.isEmpty) return const <CameraGroupSummary>[];
    final sorted = List<CameraGroupSummary>.of(groups)
      ..sort((a, b) {
        final offCmp = b.offlineCount.compareTo(a.offlineCount);
        if (offCmp != 0) return offCmp;
        final totalCmp = b.totalCount.compareTo(a.totalCount);
        if (totalCmp != 0) return totalCmp;
        return a.label.toLowerCase().compareTo(b.label.toLowerCase());
      });
    final maxTotal = sorted.fold<int>(
      1,
      (acc, g) => g.totalCount > acc ? g.totalCount : acc,
    );
    return List<CameraGroupSummary>.unmodifiable([
      for (final g in sorted)
        CameraGroupSummary(
          id: g.id,
          rawKey: g.rawKey,
          label: g.label,
          groupBy: g.groupBy,
          totalCount: g.totalCount,
          offlineCount: g.offlineCount,
          onlineCount: g.onlineCount,
          unknownCount: g.unknownCount,
          fraction: (g.totalCount / maxTotal).clamp(0.0, 1.0),
        ),
    ]);
  }

  Map<String, Object?> toCacheJson() => <String, Object?>{
    'id': id,
    if (rawKey != null) 'raw_key': rawKey,
    'label': label,
    'group_by': groupBy.name,
    'total_count': totalCount,
    'offline_count': offlineCount,
    'online_count': onlineCount,
    'unknown_count': unknownCount,
    'fraction': fraction,
  };

  static CameraGroupSummary? fromCacheJson(Map<String, Object?> json) {
    final id = asString(json['id']);
    final label = asString(json['label']);
    final groupByName = asString(json['group_by']);
    final total = asInt(json['total_count']);
    final offline = asInt(json['offline_count']);
    final online = asInt(json['online_count']);
    final unknown = asInt(json['unknown_count']);
    if (id == null ||
        id.isEmpty ||
        label == null ||
        label.isEmpty ||
        groupByName == null ||
        total == null ||
        offline == null ||
        online == null ||
        unknown == null ||
        total < 0 ||
        offline < 0 ||
        online < 0 ||
        unknown < 0) {
      return null;
    }
    CameraGroupBy? groupBy;
    for (final value in CameraGroupBy.values) {
      if (value.name == groupByName) {
        groupBy = value;
        break;
      }
    }
    if (groupBy == null) return null;
    final fraction = (asDouble(json['fraction']) ?? 0.0).clamp(0.0, 1.0);
    return CameraGroupSummary(
      id: id,
      rawKey: asString(json['raw_key']),
      label: label,
      groupBy: groupBy,
      totalCount: total,
      offlineCount: offline,
      onlineCount: online,
      unknownCount: unknown,
      fraction: fraction,
    );
  }
}

/// Server-backed fleet snapshot for `CamerasScreen`.
class CameraFleetSnapshot {
  const CameraFleetSnapshot({
    required this.totalCount,
    required this.onlineCount,
    required this.offlineCount,
    required this.unknownCount,
    required this.asOf,
    this.groups = const <CameraGroupBy, List<CameraGroupSummary>>{},
    this.recentMotion = const <CameraSource>[],
    this.sampleCameras = const <CameraSource>[],
  });

  final int totalCount;
  final int onlineCount;
  final int offlineCount;
  final int unknownCount;
  final DateTime asOf;
  final Map<CameraGroupBy, List<CameraGroupSummary>> groups;
  final List<CameraSource> recentMotion;
  final List<CameraSource> sampleCameras;

  bool get isSmallFleet => totalCount <= kSmallCameraFleetThreshold;

  String get primaryHeadline {
    if (offlineCount > 0) {
      return '${formatCameraCount(offlineCount)} offline';
    }
    if (totalCount > 0 && onlineCount == totalCount) {
      return totalCount == 1
          ? '1 camera is online'
          : 'All ${formatCameraCount(totalCount)} cameras are online';
    }
    if (totalCount > 0) {
      return '${formatCameraCount(totalCount)} cameras';
    }
    return 'No cameras configured';
  }

  String get subtitle {
    if (totalCount == 0) return 'No cameras configured yet.';
    final onlineText = formatCameraCount(onlineCount);
    final totalText = formatCameraCount(totalCount);
    if (unknownCount > 0) {
      return '$onlineText of $totalText online · '
          '${formatCameraCount(unknownCount)} unknown';
    }
    return '$onlineText of $totalText online';
  }

  /// Builds worst-first vendor group summaries from a list of camera records.
  static List<CameraGroupSummary> vendorGroupsFromCameras(
    List<CameraSource> cameras,
  ) {
    final vendorBuckets = <String, ({int on, int off, int unk})>{};
    for (final cam in cameras) {
      if (cam.isRetired) continue;
      final vendor = cam.vendor?.trim();
      final key = (vendor != null && vendor.isNotEmpty)
          ? vendor
          : CameraGroupBy.vendor.emptyLabel;
      final cur = vendorBuckets[key] ?? (on: 0, off: 0, unk: 0);
      if (cam.isOnline) {
        vendorBuckets[key] = (on: cur.on + 1, off: cur.off, unk: cur.unk);
      } else if (cam.isOffline) {
        vendorBuckets[key] = (on: cur.on, off: cur.off + 1, unk: cur.unk);
      } else {
        vendorBuckets[key] = (on: cur.on, off: cur.off, unk: cur.unk + 1);
      }
    }
    return CameraGroupSummary.sortWorstFirst([
      for (final entry in vendorBuckets.entries)
        CameraGroupSummary(
          id: entry.key == CameraGroupBy.vendor.emptyLabel
              ? '__unassigned__'
              : entry.key,
          rawKey: entry.key == CameraGroupBy.vendor.emptyLabel
              ? null
              : entry.key,
          label: entry.key,
          groupBy: CameraGroupBy.vendor,
          totalCount: entry.value.on + entry.value.off + entry.value.unk,
          offlineCount: entry.value.off,
          onlineCount: entry.value.on,
          unknownCount: entry.value.unk,
          fraction: 0,
        ),
    ]);
  }

  /// Builds a [CameraFleetSnapshot] from a bounded list of camera rows (used
  /// as fallback when the server rejects `stats:` queries with HTTP 400).
  factory CameraFleetSnapshot.fromCameras(
    List<CameraSource> cameras, {
    required DateTime asOf,
    List<CameraSource>? recentMotion,
  }) {
    var online = 0;
    var offline = 0;
    var unknown = 0;
    for (final cam in cameras) {
      if (cam.isRetired) continue;
      if (cam.isOnline) {
        online++;
      } else if (cam.isOffline) {
        offline++;
      } else {
        unknown++;
      }
    }
    final vendorGroups = vendorGroupsFromCameras(cameras);
    final motion =
        recentMotion ??
        cameras
            .where((c) => c.lastEventType?.trim().toLowerCase() == 'motion')
            .take(kMaxRecentMotionCameras)
            .toList(growable: false);
    return CameraFleetSnapshot(
      totalCount: online + offline + unknown,
      onlineCount: online,
      offlineCount: offline,
      unknownCount: unknown,
      asOf: asOf,
      groups: Map.unmodifiable({CameraGroupBy.vendor: vendorGroups}),
      recentMotion: List.unmodifiable(motion.take(kMaxRecentMotionCameras)),
      sampleCameras: List.unmodifiable(cameras),
    );
  }

  Map<String, Object?> toCacheJson() => <String, Object?>{
    'total_count': totalCount,
    'online_count': onlineCount,
    'offline_count': offlineCount,
    'unknown_count': unknownCount,
    'as_of': asOf.toUtc().toIso8601String(),
    'groups': <String, Object?>{
      for (final entry in groups.entries)
        entry.key.name: [for (final group in entry.value) group.toCacheJson()],
    },
    'recent_motion': [
      for (final cam in recentMotion.take(kMaxRecentMotionCameras))
        cam.toCacheJson(),
    ],
    'sample_cameras': [
      for (final cam in sampleCameras.take(kMaxCachedSampleCameras))
        cam.toCacheJson(),
    ],
  };

  static CameraFleetSnapshot? fromCacheJson(Map<String, Object?> json) {
    final total = asInt(json['total_count']);
    final online = asInt(json['online_count']);
    final offline = asInt(json['offline_count']);
    final unknown = asInt(json['unknown_count']);
    final asOf = asDateTime(json['as_of']);
    if (total == null ||
        online == null ||
        offline == null ||
        unknown == null ||
        asOf == null ||
        total < 0 ||
        online < 0 ||
        offline < 0 ||
        unknown < 0) {
      return null;
    }

    final groups = <CameraGroupBy, List<CameraGroupSummary>>{};
    final rawGroups = json['groups'];
    if (rawGroups != null) {
      final groupsMap = asJsonMap(rawGroups);
      if (groupsMap == null) return null;
      for (final by in CameraGroupBy.values) {
        final rawList = groupsMap[by.name];
        if (rawList == null) continue;
        final parsed = <CameraGroupSummary>[];
        for (final entry in asJsonList(rawList)) {
          final map = asJsonMap(entry);
          if (map == null) continue;
          final group = CameraGroupSummary.fromCacheJson(map);
          if (group != null) parsed.add(group);
        }
        groups[by] = List.unmodifiable(parsed);
      }
    }

    final recentMotion = <CameraSource>[];
    for (final entry in asJsonList(
      json['recent_motion'],
    ).take(kMaxRecentMotionCameras)) {
      final map = asJsonMap(entry);
      if (map == null) continue;
      final cam = CameraSource.fromJson(map);
      if (cam.id.isNotEmpty) recentMotion.add(cam);
    }

    final sampleCameras = <CameraSource>[];
    for (final entry in asJsonList(
      json['sample_cameras'],
    ).take(kMaxCachedSampleCameras)) {
      final map = asJsonMap(entry);
      if (map == null) continue;
      final cam = CameraSource.fromJson(map);
      if (cam.id.isNotEmpty) sampleCameras.add(cam);
    }

    return CameraFleetSnapshot(
      totalCount: total,
      onlineCount: online,
      offlineCount: offline,
      unknownCount: unknown,
      asOf: asOf,
      groups: Map.unmodifiable(groups),
      recentMotion: List.unmodifiable(recentMotion),
      sampleCameras: List.unmodifiable(sampleCameras),
    );
  }
}

/// Typed, sanitized error raised by [CameraApi].
///
/// Never includes sensitive fields such as `media_token` or `playlist_path`.
class CameraApiException implements Exception {
  const CameraApiException({
    required this.code,
    this.statusCode,
    required this.userMessage,
    this.retryAfter,
  });

  final String code;
  final int? statusCode;
  final String userMessage;
  final Duration? retryAfter;

  @override
  String toString() =>
      'CameraApiException($code'
      '${statusCode == null ? '' : ', status=$statusCode'})';
}

List<CameraIceServer> _parseIceServers(Object? value) {
  final servers = <CameraIceServer>[];
  for (final item in asJsonList(value)) {
    final parsed = CameraIceServer.tryFromJson(item);
    if (parsed != null) servers.add(parsed);
  }
  return List.unmodifiable(servers);
}
