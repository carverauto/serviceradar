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

  bool get isOnline => !isRetired && isCameraOnlineStatus(availabilityStatus);

  bool get isOffline => !isRetired && isCameraOfflineStatus(availabilityStatus);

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

/// `availability_status` values counted as online.
const Set<String> kCameraOnlineStatuses = {
  'available',
  'online',
  'active',
  'healthy',
};

/// `availability_status` values counted as offline, including SRQL's
/// `missing` for cameras that stopped reporting.
const Set<String> kCameraOfflineStatuses = {
  'unavailable',
  'offline',
  'unreachable',
  'down',
  'error',
  'missing',
};

/// Availability filter token selecting [kCameraOnlineStatuses].
const String kCameraAvailableFilter = 'available';

/// Availability filter token selecting [kCameraOfflineStatuses].
const String kCameraUnavailableFilter = 'unavailable';

/// Returns the `availability_status` values an availability filter selects.
Set<String> cameraStatusesForAvailability(String availability) =>
    switch (availability) {
      kCameraAvailableFilter => kCameraOnlineStatuses,
      kCameraUnavailableFilter => kCameraOfflineStatuses,
      _ => {availability},
    };

/// Returns `true` when [status] represents an online/available camera.
bool isCameraOnlineStatus(String? status) =>
    kCameraOnlineStatuses.contains(status?.trim().toLowerCase());

/// Returns `true` when [status] represents an offline/unavailable/missing camera.
bool isCameraOfflineStatus(String? status) =>
    kCameraOfflineStatuses.contains(status?.trim().toLowerCase());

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

  /// Builds a [CameraFleetSnapshot] from a bounded list of camera rows.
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

/// Detection mode filter for camera event clips.
enum CameraDetectionMode {
  smart('smart', 'Smart'),
  basic('basic', 'Basic'),
  all('all', 'All');

  const CameraDetectionMode(this.wireName, this.label);

  final String wireName;
  final String label;
}

/// Event clip category filter matching web's `RecordingEventClips` categories.
enum CameraDetectionCategory {
  all('all', 'All', false),
  person('person', 'Person', true),
  vehicle('vehicle', 'Vehicle', true),
  animal('animal', 'Animal', true),
  package('package', 'Package', true),
  customDetection('custom_detection', 'Custom', true),
  motion('motion', 'Motion', false),
  cameraEvent('camera_event', 'Event', false),
  recording('recording', 'Recording', false);

  const CameraDetectionCategory(this.wireName, this.label, this.isSmart);

  final String wireName;
  final String label;
  final bool isSmart;

  static CameraDetectionCategory fromWire(String? raw) {
    final normalized = raw?.trim().toLowerCase();
    if (normalized == null || normalized.isEmpty) {
      return CameraDetectionCategory.all;
    }
    for (final value in CameraDetectionCategory.values) {
      if (value.wireName == normalized) return value;
    }
    return switch (normalized) {
      'custom' => CameraDetectionCategory.customDetection,
      'event' => CameraDetectionCategory.cameraEvent,
      _ => CameraDetectionCategory.all,
    };
  }
}

/// Normalized bounding box with coordinates clamped to `[0.0, 1.0]`.
class CameraBbox {
  const CameraBbox({
    required this.x1,
    required this.y1,
    required this.x2,
    required this.y2,
  });

  final double x1;
  final double y1;
  final double x2;
  final double y2;

  double get width => x2 - x1;
  double get height => y2 - y1;

  /// Parses `[x1, y1, x2, y2]` lists or `{x1, y1, x2, y2}`,
  /// `{bbox_x1, bbox_y1, bbox_x2, bbox_y2}`, or `{x, y, w, h}` maps.
  ///
  /// Returns `null` if coordinates are missing, non-finite, or degenerate
  /// after clamping to `[0.0, 1.0]`.
  static CameraBbox? tryFromJson(Object? raw) {
    double? x1;
    double? y1;
    double? x2;
    double? y2;

    if (raw is List && raw.length == 4) {
      x1 = asDouble(raw[0]);
      y1 = asDouble(raw[1]);
      x2 = asDouble(raw[2]);
      y2 = asDouble(raw[3]);
    } else {
      final map = asJsonMap(raw);
      if (map == null) return null;
      x1 = asDouble(map['x1']) ?? asDouble(map['bbox_x1']);
      y1 = asDouble(map['y1']) ?? asDouble(map['bbox_y1']);
      x2 = asDouble(map['x2']) ?? asDouble(map['bbox_x2']);
      y2 = asDouble(map['y2']) ?? asDouble(map['bbox_y2']);
      if (x1 == null || y1 == null || x2 == null || y2 == null) {
        final x = asDouble(map['x']);
        final y = asDouble(map['y']);
        final w = asDouble(map['w']) ?? asDouble(map['width']);
        final h = asDouble(map['h']) ?? asDouble(map['height']);
        if (x != null &&
            y != null &&
            w != null &&
            h != null &&
            w > 0 &&
            h > 0) {
          x1 = x;
          y1 = y;
          x2 = x + w;
          y2 = y + h;
        }
      }
    }

    if (x1 == null || y1 == null || x2 == null || y2 == null) return null;
    if (!x1.isFinite || !y1.isFinite || !x2.isFinite || !y2.isFinite) {
      return null;
    }

    final cx1 = x1.clamp(0.0, 1.0);
    final cy1 = y1.clamp(0.0, 1.0);
    final cx2 = x2.clamp(0.0, 1.0);
    final cy2 = y2.clamp(0.0, 1.0);
    if (!(cx2 > cx1 && cy2 > cy1)) return null;

    return CameraBbox(x1: cx1, y1: cy1, x2: cx2, y2: cy2);
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CameraBbox &&
          x1 == other.x1 &&
          y1 == other.y1 &&
          x2 == other.x2 &&
          y2 == other.y2;

  @override
  int get hashCode => Object.hash(x1, y1, x2, y2);

  @override
  String toString() => 'CameraBbox($x1, $y1, $x2, $y2)';
}

/// Coalesced event or detection clip on a camera recording timeline.
class CameraEventClip {
  const CameraEventClip({
    required this.id,
    required this.category,
    this.smartType = 'basic',
    this.sourceKind = 'recording',
    this.label = '',
    this.labelKey = '',
    this.confidence,
    this.severityId = 1,
    this.occurrenceCount = 1,
    required this.startUs,
    required this.endUs,
    required this.peakTsUs,
    this.catalogEntryId,
    this.visualFrameId,
    this.bbox,
    this.thumbnailUrl,
    this.dominantColors = const [],
    this.captionText,
    this.actionTags = const [],
    this.eventId,
    this.message,
  });

  final String id;
  final CameraDetectionCategory category;
  final String smartType;
  final String sourceKind;
  final String label;
  final String labelKey;
  final double? confidence;
  final int severityId;
  final int occurrenceCount;
  final int startUs;
  final int endUs;
  final int peakTsUs;
  final String? catalogEntryId;
  final String? visualFrameId;
  final CameraBbox? bbox;
  final String? thumbnailUrl;
  final List<String> dominantColors;
  final String? captionText;
  final List<String> actionTags;
  final String? eventId;
  final String? message;

  DateTime get startAt =>
      DateTime.fromMicrosecondsSinceEpoch(startUs, isUtc: true);

  DateTime get endAt => DateTime.fromMicrosecondsSinceEpoch(endUs, isUtc: true);

  DateTime get peakAt =>
      DateTime.fromMicrosecondsSinceEpoch(peakTsUs, isUtc: true);

  Duration get duration {
    final spanUs = endUs - startUs;
    return Duration(microseconds: spanUs < 0 ? 0 : spanUs);
  }

  String get effectiveLabel {
    final trimmed = label.trim();
    return trimmed.isNotEmpty ? trimmed : category.label;
  }

  int? get confidencePercent {
    final value = confidence;
    if (value == null || !value.isFinite) return null;
    final pct = value <= 1.0 ? value * 100.0 : value;
    return pct.round().clamp(0, 100);
  }

  factory CameraEventClip.fromJson(Map<String, Object?> json) {
    final attrs = asJsonMap(json['attributes']);
    final category = CameraDetectionCategory.fromWire(
      asString(json['category']),
    );
    final startUs = asInt(json['start_us']) ?? 0;
    final endUs = asInt(json['end_us']) ?? startUs;
    final peakTsUs = asInt(json['peak_ts_us']) ?? startUs;
    final rawLabel = asString(json['label']) ?? '';
    final rawLabelKey = asString(json['label_key']) ?? '';
    final rawColors = json['dominant_colors'] ?? attrs?['dominant_colors'];
    final rawActions = json['action_tags'] ?? attrs?['action_tags'];
    final rawCaption =
        asString(json['caption_text']) ?? asString(attrs?['caption_text']);
    final trimmedCaption = rawCaption?.trim();
    final rawMessage = asString(json['message']) ?? asString(attrs?['message']);
    final trimmedMessage = rawMessage?.trim();

    return CameraEventClip(
      id: asStringOrEmpty(json['id']),
      category: category,
      smartType:
          asString(json['smart_type']) ??
          (category.isSmart ? 'smart' : 'basic'),
      sourceKind: asString(json['source_kind']) ?? 'recording',
      label: rawLabel.isNotEmpty ? rawLabel : category.label,
      labelKey: rawLabelKey.isNotEmpty ? rawLabelKey : category.wireName,
      confidence: _normalizeConfidence(
        asDouble(json['confidence']) ?? asDouble(json['score']),
      ),
      severityId: asInt(json['severity_id']) ?? 1,
      occurrenceCount: asInt(json['occurrence_count']) ?? 1,
      startUs: startUs,
      endUs: endUs,
      peakTsUs: peakTsUs,
      catalogEntryId: _nonEmptyString(json['catalog_entry_id']),
      visualFrameId: _nonEmptyString(json['visual_frame_id']),
      bbox: CameraBbox.tryFromJson(
        json['bbox'] ?? json['bbox_norm'] ?? attrs?['bbox'],
      ),
      thumbnailUrl: _nonEmptyString(json['thumbnail_url']),
      dominantColors: asStringList(rawColors)
          .where((c) => c.trim().isNotEmpty)
          .toList(growable: false),
      captionText: (trimmedCaption == null || trimmedCaption.isEmpty)
          ? null
          : trimmedCaption,
      actionTags: asStringList(rawActions)
          .where((t) => t.trim().isNotEmpty)
          .toList(growable: false),
      eventId: _nonEmptyString(json['event_id']),
      message: (trimmedMessage == null || trimmedMessage.isEmpty)
          ? null
          : trimmedMessage,
    );
  }
}

/// Lightweight timeline marker representing a coalesced event clip.
class CameraEventMarker {
  const CameraEventMarker({
    required this.id,
    required this.category,
    this.smartType = 'basic',
    this.sourceKind = 'visual_ai',
    this.label = '',
    this.confidence,
    required this.startUs,
    required this.endUs,
    required this.peakTsUs,
    this.visualFrameId,
    this.bbox,
    this.thumbnailUrl,
  });

  final String id;
  final CameraDetectionCategory category;
  final String smartType;
  final String sourceKind;
  final String label;
  final double? confidence;
  final int startUs;
  final int endUs;
  final int peakTsUs;
  final String? visualFrameId;
  final CameraBbox? bbox;
  final String? thumbnailUrl;

  DateTime get peakAt =>
      DateTime.fromMicrosecondsSinceEpoch(peakTsUs, isUtc: true);

  factory CameraEventMarker.fromJson(Map<String, Object?> json) {
    final category = CameraDetectionCategory.fromWire(
      asString(json['category']),
    );
    final startUs = asInt(json['start_us']) ?? 0;
    final endUs = asInt(json['end_us']) ?? startUs;
    final peakTsUs = asInt(json['peak_ts_us']) ?? startUs;
    final rawLabel = asString(json['label']) ?? '';
    return CameraEventMarker(
      id: asStringOrEmpty(json['id']),
      category: category,
      smartType:
          asString(json['smart_type']) ??
          (category.isSmart ? 'smart' : 'basic'),
      sourceKind: asString(json['source_kind']) ?? 'visual_ai',
      label: rawLabel.isNotEmpty ? rawLabel : category.label,
      confidence: _normalizeConfidence(
        asDouble(json['confidence']) ?? asDouble(json['score']),
      ),
      startUs: startUs,
      endUs: endUs,
      peakTsUs: peakTsUs,
      visualFrameId: _nonEmptyString(json['visual_frame_id']),
      bbox: CameraBbox.tryFromJson(json['bbox'] ?? json['bbox_norm']),
      thumbnailUrl: _nonEmptyString(json['thumbnail_url']),
    );
  }
}

/// Facet count entry for dynamic event labels.
class CameraLabelFacet {
  const CameraLabelFacet({
    required this.labelKey,
    required this.label,
    required this.count,
  });

  final String labelKey;
  final String label;
  final int count;

  factory CameraLabelFacet.fromJson(Map<String, Object?> json) {
    final labelKey = asStringOrEmpty(json['label_key']);
    final label = asString(json['label'])?.trim();
    return CameraLabelFacet(
      labelKey: labelKey,
      label: (label == null || label.isEmpty) ? labelKey : label,
      count: asInt(json['count']) ?? 0,
    );
  }
}

/// Paginated event clips response from `GET /api/cameras/:id/timeline/clips`.
class CameraEventClipsPage {
  const CameraEventClipsPage({
    required this.cameraSourceId,
    required this.fromUs,
    required this.toUs,
    this.clips = const [],
    this.markers = const [],
    this.counts = const {},
    this.sourceCounts = const {},
    this.labelCounts = const [],
    this.page = 1,
    this.perPage = 24,
    this.totalCount = 0,
    this.totalPages = 1,
  });

  final String cameraSourceId;
  final int fromUs;
  final int toUs;
  final List<CameraEventClip> clips;
  final List<CameraEventMarker> markers;
  final Map<String, int> counts;
  final Map<String, int> sourceCounts;
  final List<CameraLabelFacet> labelCounts;
  final int page;
  final int perPage;
  final int totalCount;
  final int totalPages;

  factory CameraEventClipsPage.fromJson(Map<String, Object?> json) {
    final map = asJsonMap(json['data']) ?? json;
    final clips = <CameraEventClip>[];
    for (final raw in asJsonList(map['clips'])) {
      final clipMap = asJsonMap(raw);
      if (clipMap != null) clips.add(CameraEventClip.fromJson(clipMap));
    }
    final markers = <CameraEventMarker>[];
    for (final raw in asJsonList(map['markers'])) {
      final markerMap = asJsonMap(raw);
      if (markerMap != null) markers.add(CameraEventMarker.fromJson(markerMap));
    }
    final labelCounts = <CameraLabelFacet>[];
    for (final raw in asJsonList(map['label_counts'])) {
      final facetMap = asJsonMap(raw);
      if (facetMap != null) {
        labelCounts.add(CameraLabelFacet.fromJson(facetMap));
      }
    }
    final totalPages = asInt(map['total_pages']) ?? 1;
    return CameraEventClipsPage(
      cameraSourceId: asStringOrEmpty(map['camera_source_id']),
      fromUs: asInt(map['from_us']) ?? 0,
      toUs: asInt(map['to_us']) ?? 0,
      clips: List.unmodifiable(clips),
      markers: List.unmodifiable(markers),
      counts: _parseIntMap(map['counts']),
      sourceCounts: _parseIntMap(map['source_counts']),
      labelCounts: List.unmodifiable(labelCounts),
      page: (asInt(map['page']) ?? 1).clamp(1, totalPages < 1 ? 1 : totalPages),
      perPage: asInt(map['per_page']) ?? 24,
      totalCount: asInt(map['total_count']) ?? clips.length,
      totalPages: totalPages < 1 ? 1 : totalPages,
    );
  }
}

/// Normalized bounding-box detection rendered over recorded video playback.
class CameraOverlayDetection {
  const CameraOverlayDetection({
    this.visualFrameId,
    required this.timelineTsUs,
    this.startUs,
    this.endUs,
    required this.bbox,
    required this.objectClass,
    this.score,
    this.dominantColors = const [],
    this.timeBasis = 'received',
  });

  final String? visualFrameId;
  final int timelineTsUs;
  final int? startUs;
  final int? endUs;
  final CameraBbox bbox;
  final String objectClass;
  final double? score;
  final List<String> dominantColors;
  final String timeBasis;

  static CameraOverlayDetection? tryFromJson(
    Map<String, Object?> json, {
    Map<String, Object?>? parent,
  }) {
    final bbox = CameraBbox.tryFromJson(
      json['bbox'] ??
          json['bbox_norm'] ??
          parent?['bbox'] ??
          parent?['bbox_norm'],
    );
    if (bbox == null) return null;

    final rawScore =
        asDouble(json['score']) ??
        asDouble(json['confidence']) ??
        asDouble(json['similarity']) ??
        asDouble(parent?['score']) ??
        asDouble(parent?['similarity']);

    final timelineTsUs =
        asInt(json['timeline_ts_us']) ??
        asInt(json['timelineTsUs']) ??
        asInt(json['best_timeline_ts_us']) ??
        asInt(json['peak_ts_us']) ??
        asInt(parent?['timeline_ts_us']) ??
        asInt(parent?['timelineTsUs']) ??
        asInt(parent?['best_timeline_ts_us']) ??
        0;

    final rawColors = json['dominant_colors'] ?? parent?['dominant_colors'];
    final objectClass =
        _nonEmptyString(json['object_class']) ??
        _nonEmptyString(json['objectClass']) ??
        _nonEmptyString(json['class']) ??
        _nonEmptyString(parent?['object_class']) ??
        'object';

    return CameraOverlayDetection(
      visualFrameId:
          _nonEmptyString(json['visual_frame_id']) ??
          _nonEmptyString(json['visualFrameId']) ??
          _nonEmptyString(parent?['visual_frame_id']) ??
          _nonEmptyString(parent?['visualFrameId']),
      timelineTsUs: timelineTsUs,
      startUs: asInt(json['start_us']) ?? asInt(parent?['start_us']),
      endUs: asInt(json['end_us']) ?? asInt(parent?['end_us']),
      bbox: bbox,
      objectClass: objectClass,
      score: _normalizeConfidence(rawScore),
      dominantColors: asStringList(rawColors)
          .where((c) => c.trim().isNotEmpty)
          .toList(growable: false),
      timeBasis:
          _nonEmptyString(json['time_basis']) ??
          _nonEmptyString(json['timeBasis']) ??
          _nonEmptyString(parent?['time_basis']) ??
          _nonEmptyString(parent?['timeBasis']) ??
          'received',
    );
  }

  /// Parses flat detection entries as well as frame-grouped entries containing
  /// a nested `detections` list.
  static List<CameraOverlayDetection> listFromJson(Object? raw) {
    final result = <CameraOverlayDetection>[];
    for (final entry in asJsonList(raw)) {
      final map = asJsonMap(entry);
      if (map == null) continue;
      final nested = asJsonList(map['detections']);
      if (nested.isNotEmpty) {
        for (final child in nested) {
          final childMap = asJsonMap(child);
          if (childMap == null) continue;
          final parsed = CameraOverlayDetection.tryFromJson(
            childMap,
            parent: map,
          );
          if (parsed != null) result.add(parsed);
        }
      } else {
        final parsed = CameraOverlayDetection.tryFromJson(map);
        if (parsed != null) result.add(parsed);
      }
    }
    return List.unmodifiable(result);
  }
}

/// Result hit from `GET /api/cameras/search`.
class CameraSemanticSearchHit {
  const CameraSemanticSearchHit({
    required this.cameraSourceId,
    required this.cameraDisplayName,
    this.deviceUid,
    this.streamProfileId,
    this.catalogEntryId,
    this.visualFrameId,
    required this.clipStartUs,
    required this.clipEndUs,
    required this.bestTimelineTsUs,
    this.timeBasis = 'received',
    this.timeUncertainty = 'unmeasured',
    required this.score,
    this.regionKind = 'scene',
    this.objectClass,
    this.dominantColors = const [],
    this.bbox,
    this.frameDetections = const [],
    this.hasBlockThumbnail,
    this.thumbnailUrl,
    this.captionText,
    this.actionTags = const [],
    this.matchSources = const [],
    this.cameraRetiredAt,
  });

  final String cameraSourceId;
  final String cameraDisplayName;
  final String? deviceUid;
  final String? streamProfileId;
  final String? catalogEntryId;
  final String? visualFrameId;
  final int clipStartUs;
  final int clipEndUs;
  final int bestTimelineTsUs;
  final String timeBasis;
  final String timeUncertainty;
  final double score;
  final String regionKind;
  final String? objectClass;
  final List<String> dominantColors;
  final CameraBbox? bbox;
  final List<CameraOverlayDetection> frameDetections;
  final bool? hasBlockThumbnail;
  final String? thumbnailUrl;
  final String? captionText;
  final List<String> actionTags;
  final List<String> matchSources;
  final DateTime? cameraRetiredAt;

  DateTime get bestAt =>
      DateTime.fromMicrosecondsSinceEpoch(bestTimelineTsUs, isUtc: true);

  DateTime get clipStartAt =>
      DateTime.fromMicrosecondsSinceEpoch(clipStartUs, isUtc: true);

  DateTime get clipEndAt =>
      DateTime.fromMicrosecondsSinceEpoch(clipEndUs, isUtc: true);

  int get scorePercent => (score.clamp(0.0, 1.0) * 100.0).round();

  factory CameraSemanticSearchHit.fromJson(Map<String, Object?> json) {
    final bestTsUs =
        asInt(json['best_timeline_ts_us']) ??
        asInt(json['peak_timeline_ts_us']) ??
        asInt(json['timeline_ts_us']) ??
        0;
    final clipStartUs =
        asInt(json['clip_start_us']) ?? asInt(json['hit_start_us']) ?? bestTsUs;
    final rawClipEndUs =
        asInt(json['clip_end_us']) ?? asInt(json['hit_end_us']);
    final clipEndUs =
        rawClipEndUs ??
        (clipStartUs + 2000000 > bestTsUs ? clipStartUs + 2000000 : bestTsUs);
    final rawScore =
        asDouble(json['score']) ??
        asDouble(json['similarity']) ??
        asDouble(json['peak_similarity']) ??
        0.0;
    final rawCaption = asString(json['caption_text'])?.trim();
    final rawDisplayName =
        asString(json['camera_display_name'])?.trim() ??
        asString(json['display_name'])?.trim();

    return CameraSemanticSearchHit(
      cameraSourceId: asStringOrEmpty(json['camera_source_id']),
      cameraDisplayName: (rawDisplayName == null || rawDisplayName.isEmpty)
          ? 'Unknown camera'
          : rawDisplayName,
      deviceUid: _nonEmptyString(json['device_uid']),
      streamProfileId: _nonEmptyString(json['stream_profile_id']),
      catalogEntryId: _nonEmptyString(json['catalog_entry_id']),
      visualFrameId: _nonEmptyString(json['visual_frame_id']),
      clipStartUs: clipStartUs,
      clipEndUs: clipEndUs,
      bestTimelineTsUs: bestTsUs,
      timeBasis: _nonEmptyString(json['time_basis']) ?? 'received',
      timeUncertainty:
          _nonEmptyString(json['time_uncertainty']) ?? 'unmeasured',
      score: rawScore.clamp(0.0, 1.0),
      regionKind:
          _nonEmptyString(json['region_kind']) ??
          _nonEmptyString(json['embedding_kind']) ??
          'scene',
      objectClass: _nonEmptyString(json['object_class']),
      dominantColors: asStringList(json['dominant_colors'])
          .where((c) => c.trim().isNotEmpty)
          .toList(growable: false),
      bbox: CameraBbox.tryFromJson(json['bbox'] ?? json['bbox_norm']),
      frameDetections: CameraOverlayDetection.listFromJson(
        json['frame_detections'],
      ),
      hasBlockThumbnail: asBool(json['has_block_thumbnail']),
      thumbnailUrl: _nonEmptyString(json['thumbnail_url']),
      captionText: (rawCaption == null || rawCaption.isEmpty)
          ? null
          : rawCaption,
      actionTags: asStringList(json['action_tags'])
          .where((t) => t.trim().isNotEmpty)
          .toList(growable: false),
      matchSources: asStringList(json['match_sources'])
          .where((s) => s.trim().isNotEmpty)
          .toList(growable: false),
      cameraRetiredAt: asDateTime(json['camera_retired_at']),
    );
  }
}

/// Response wrapper for `GET /api/cameras/search`.
class CameraSemanticSearchResult {
  const CameraSemanticSearchResult({
    required this.query,
    this.timeBasis = 'received',
    this.timeUncertainty = 'unmeasured',
    this.results = const [],
  });

  final String query;
  final String timeBasis;
  final String timeUncertainty;
  final List<CameraSemanticSearchHit> results;

  factory CameraSemanticSearchResult.fromJson(Map<String, Object?> json) {
    final map = asJsonMap(json['data']) ?? json;
    final hits = <CameraSemanticSearchHit>[];
    for (final raw in asJsonList(map['results'])) {
      final hitMap = asJsonMap(raw);
      if (hitMap != null) hits.add(CameraSemanticSearchHit.fromJson(hitMap));
    }
    return CameraSemanticSearchResult(
      query: asStringOrEmpty(map['query']),
      timeBasis: _nonEmptyString(map['time_basis']) ?? 'received',
      timeUncertainty: _nonEmptyString(map['time_uncertainty']) ?? 'unmeasured',
      results: List.unmodifiable(hits),
    );
  }
}

/// Response wrapper for `GET /api/cameras/:id/timeline/overlays`.
class CameraTimelineOverlaysResult {
  const CameraTimelineOverlaysResult({
    required this.vantageAvailable,
    this.detections = const [],
  });

  final bool vantageAvailable;
  final List<CameraOverlayDetection> detections;

  factory CameraTimelineOverlaysResult.fromJson(Map<String, Object?> json) {
    final map = asJsonMap(json['data']) ?? json;
    final available = asBool(map['vantage_available']) ?? true;
    final rawDetections = map['detections'] ?? map['frames'];
    return CameraTimelineOverlaysResult(
      vantageAvailable: available,
      detections: CameraOverlayDetection.listFromJson(rawDetections),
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

  /// True for 401/403 responses: the caller is no longer authorized.
  bool get isAccessDenied => statusCode == 401 || statusCode == 403;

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

Map<String, int> _parseIntMap(Object? value) {
  final map = asJsonMap(value);
  if (map == null) return const {};
  final result = <String, int>{};
  for (final entry in map.entries) {
    final parsed = asInt(entry.value);
    if (parsed != null) result[entry.key] = parsed;
  }
  return Map.unmodifiable(result);
}

double? _normalizeConfidence(double? raw) {
  if (raw == null || !raw.isFinite) return null;
  if (raw > 1.0) return (raw / 100.0).clamp(0.0, 1.0);
  return raw.clamp(0.0, 1.0);
}

String? _nonEmptyString(Object? value) {
  final trimmed = asString(value)?.trim();
  return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
}
