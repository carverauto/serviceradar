import 'json_helpers.dart';

/// Known mobile feature flags returned by `/api/mobile/v1/bootstrap`.
enum MobileFeatureId {
  dashboards('dashboards'),
  devices('devices'),
  observability('observability'),
  flows('flows'),
  cameras('cameras'),
  cameraLiveView('camera_live_view'),
  unknown('unknown');

  const MobileFeatureId(this.wireName);
  final String wireName;

  static MobileFeatureId fromWire(String? value) {
    for (final id in values) {
      if (id.wireName == value) return id;
    }
    return MobileFeatureId.unknown;
  }
}

/// Reasons a feature may be unavailable on an installation.
enum FeatureUnavailableReason {
  permissionRequired('permission_required'),
  starrocksRequired('starrocks_required'),
  webrtcDisabled('webrtc_disabled'),
  unknown('unknown');

  const FeatureUnavailableReason(this.wireName);
  final String wireName;

  static FeatureUnavailableReason? fromWire(String? value) {
    if (value == null || value.isEmpty) return null;
    for (final reason in values) {
      if (reason.wireName == value) return reason;
    }
    return FeatureUnavailableReason.unknown;
  }
}

class FeatureStatus {
  const FeatureStatus({
    required this.id,
    required this.rawId,
    required this.available,
    this.reason,
    this.rawReason,
  });

  final MobileFeatureId id;
  final String rawId;
  final bool available;
  final FeatureUnavailableReason? reason;
  final String? rawReason;

  factory FeatureStatus.fromJson(Map<String, Object?> json) {
    final rawId = asStringOrEmpty(json['id']);
    final rawReason = asString(json['reason']);
    return FeatureStatus(
      id: MobileFeatureId.fromWire(rawId),
      rawId: rawId,
      available: asBool(json['available']) ?? false,
      reason: FeatureUnavailableReason.fromWire(rawReason),
      rawReason: rawReason,
    );
  }
}

class MobileUser {
  const MobileUser({
    required this.id,
    required this.displayName,
    required this.email,
    required this.role,
    this.timezone,
  });

  final String id;
  final String displayName;
  final String email;
  final String role;
  final String? timezone;

  factory MobileUser.fromJson(Map<String, Object?> json) {
    return MobileUser(
      id: asStringOrEmpty(json['id']),
      displayName: asStringOrEmpty(json['display_name']),
      email: asStringOrEmpty(json['email']),
      role: asStringOrEmpty(json['role']),
      timezone: asString(json['timezone']),
    );
  }
}

class HomeDashboardRef {
  const HomeDashboardRef({
    required this.id,
    required this.type,
    required this.title,
    required this.native,
    this.path,
  });

  final String id;
  final String type;
  final String title;
  final bool native;
  final String? path;

  factory HomeDashboardRef.fromJson(Map<String, Object?> json) {
    return HomeDashboardRef(
      id: asStringOrEmpty(json['id']),
      type: asString(json['type']) ?? 'authored',
      title: asStringOrEmpty(json['title']),
      native: asBool(json['native']) ?? false,
      path: sanitizeWebPath(asString(json['path'])),
    );
  }
}

class BootstrapInfo {
  const BootstrapInfo({
    required this.apiLevel,
    required this.user,
    required this.permissions,
    required this.features,
    this.homeDashboard,
  });

  final int apiLevel;
  final MobileUser user;
  final Set<String> permissions;
  final Map<String, FeatureStatus> features;
  final HomeDashboardRef? homeDashboard;

  bool isFeatureAvailable(MobileFeatureId id) =>
      features[id.wireName]?.available ?? false;

  FeatureUnavailableReason? featureReason(MobileFeatureId id) =>
      features[id.wireName]?.reason;

  bool hasPermission(String permission) => permissions.contains(permission);

  static BootstrapInfo? tryFromJson(Object? decoded) {
    final json = asJsonMap(decoded);
    if (json == null) return null;
    final userJson = asJsonMap(json['user']);
    if (userJson == null) return null;
    final featureMap = <String, FeatureStatus>{};
    for (final raw in asJsonList(json['features'])) {
      final map = asJsonMap(raw);
      if (map == null) continue;
      final status = FeatureStatus.fromJson(map);
      if (status.rawId.isNotEmpty) {
        featureMap[status.rawId] = status;
      }
    }
    final homeJson = asJsonMap(json['home_dashboard']);
    return BootstrapInfo(
      apiLevel: asInt(json['api_level']) ?? 1,
      user: MobileUser.fromJson(userJson),
      permissions: Set.unmodifiable(asStringList(json['permissions'])),
      features: Map.unmodifiable(featureMap),
      homeDashboard: homeJson == null
          ? null
          : HomeDashboardRef.fromJson(homeJson),
    );
  }
}
