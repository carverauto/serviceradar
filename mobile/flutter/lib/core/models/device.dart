import 'json_helpers.dart';

/// Presence state derived from availability and `availability_changed_at` /
/// `last_seen`.
enum DevicePresence { online, offline, notSeenOver30Days, unknown }

/// Normalized device kind label and plural phrase.
class DeviceKind {
  const DeviceKind({required this.name, required this.devices});
  final String name;
  final String devices;

  @override
  bool operator ==(Object other) =>
      other is DeviceKind && other.name == name && other.devices == devices;

  @override
  int get hashCode => Object.hash(name, devices);
}

class _KindRule {
  const _KindRule({
    required this.name,
    required this.devices,
    this.types = const [],
    this.whole = const [],
  });
  final String name;
  final String devices;
  final List<String> types;
  final List<String> whole;
}

const _otherKind = DeviceKind(
  name: 'Other devices',
  devices: 'devices of unknown type',
);

const _otherWholeTokens = {'unknown', 'other', 'other devices'};

const _ownPhrases = {
  'kvm switch',
  'kvm switches',
  'light switch',
  'light switches',
  'power switch',
  'power switches',
  'transfer switch',
  'transfer switches',
};

const _kindRules = <_KindRule>[
  _KindRule(
    name: 'Access points',
    devices: 'access points',
    types: ['access point', 'accesspoint', 'ap', 'wap'],
  ),
  _KindRule(name: 'Cameras', devices: 'cameras', types: ['camera', 'webcam']),
  _KindRule(
    name: 'Desktops',
    devices: 'desktops',
    types: ['desktop', 'desktop computer', 'workstation'],
  ),
  _KindRule(name: 'Firewalls', devices: 'firewalls', types: ['firewall']),
  _KindRule(name: 'Hubs', devices: 'hubs', whole: ['hub']),
  _KindRule(
    name: 'Hypervisors',
    devices: 'hypervisors',
    types: ['hypervisor', 'virtualization host'],
  ),
  _KindRule(
    name: 'IoT devices',
    devices: 'IoT devices',
    types: ['iot', 'iot device', 'internet of things'],
  ),
  _KindRule(name: 'Laptops', devices: 'laptops', types: ['laptop', 'notebook']),
  _KindRule(
    name: 'Load balancers',
    devices: 'load balancers',
    types: ['load balancer', 'loadbalancer'],
  ),
  _KindRule(
    name: 'Phones',
    devices: 'phones',
    types: ['phone', 'mobile', 'mobile device', 'smartphone'],
  ),
  _KindRule(name: 'Printers', devices: 'printers', types: ['printer']),
  _KindRule(
    name: 'Routers',
    devices: 'routers',
    types: ['router'],
    whole: ['gateway'],
  ),
  _KindRule(name: 'Sensors', devices: 'sensors', types: ['sensor']),
  _KindRule(
    name: 'Servers',
    devices: 'servers',
    types: ['server', 'server system'],
  ),
  _KindRule(
    name: 'Storage',
    devices: 'storage devices',
    types: ['storage', 'storage array', 'nas'],
  ),
  _KindRule(
    name: 'Switches',
    devices: 'switches',
    types: ['switch', 'switch l2', 'switch l3'],
  ),
  _KindRule(name: 'Tablets', devices: 'tablets', types: ['tablet', 'ipad']),
  _KindRule(name: 'UPS', devices: 'UPS devices', types: ['ups']),
  _KindRule(
    name: 'Virtual machines',
    devices: 'virtual machines',
    types: ['virtual machine', 'virtual', 'virtual guest', 'vm'],
  ),
];

final _separatorRegex = RegExp(r'[\s_\-/()]+');
final _pluralNoiseRegex = RegExp(r'[^a-z0-9]+');

/// Classifies a raw device `type` string following the shared device taxonomy.
DeviceKind classifyDeviceKind(String? rawType) {
  final trimmed = rawType?.trim() ?? '';
  if (trimmed.isEmpty) return _otherKind;

  final normalized = trimmed
      .toLowerCase()
      .replaceAll(_separatorRegex, ' ')
      .trim();
  if (normalized.isEmpty ||
      normalized.replaceAll(_pluralNoiseRegex, '').isEmpty) {
    return _otherKind;
  }
  if (_otherWholeTokens.contains(normalized)) return _otherKind;

  // Preserve compound types that explicitly represent another class (e.g.
  // "Light Switch", "KVM switch", "USB Hub", "Voice Gateway").
  for (final own in _ownPhrases) {
    if (normalized == own || normalized.endsWith(' $own')) {
      return DeviceKind(name: trimmed, devices: '$trimmed devices');
    }
  }

  for (final rule in _kindRules) {
    for (final w in rule.whole) {
      if (normalized == w) {
        return DeviceKind(name: rule.name, devices: rule.devices);
      }
    }
  }

  final tokens = normalized.split(' ');
  for (final rule in _kindRules) {
    for (final candidate in rule.types) {
      if (normalized == candidate ||
          _matchesPlural(normalized, candidate) ||
          _endsWithPhrase(tokens, candidate)) {
        return DeviceKind(name: rule.name, devices: rule.devices);
      }
    }
  }

  final lower = trimmed.toLowerCase();
  if (lower.endsWith('devices') || lower.endsWith('device')) {
    return DeviceKind(name: trimmed, devices: trimmed);
  }
  return DeviceKind(name: trimmed, devices: '$trimmed devices');
}

bool _matchesPlural(String value, String candidate) {
  return value == '${candidate}s' || value == '${candidate}es';
}

bool _endsWithPhrase(List<String> tokens, String candidate) {
  final parts = candidate.split(' ');
  if (tokens.length < parts.length) return false;
  if (candidate == 'switch' &&
      tokens.length >= 2 &&
      tokens[tokens.length - 2] != 'core' &&
      tokens[tokens.length - 2] != 'access' &&
      tokens[tokens.length - 2] != 'distribution' &&
      tokens[tokens.length - 2] != 'edge') {
    // Unknown modifier before "switch" (e.g. "Switch cabinet" is already excluded
    // because last token is "cabinet", while compound non-network switches keep
    // their own label).
    return false;
  }
  for (var i = 0; i < parts.length; i++) {
    final token = tokens[tokens.length - parts.length + i];
    final part = parts[i];
    if (i == parts.length - 1) {
      if (token != part && !_matchesPlural(token, part)) return false;
    } else if (token != part) {
      return false;
    }
  }
  return true;
}

class DeviceRecord {
  const DeviceRecord({
    required this.uid,
    this.hostname,
    this.name,
    this.ip,
    this.mac,
    this.deviceType,
    this.availabilityState,
    this.isAvailable,
    this.isActive,
    this.isManaged,
    this.availabilityChangedAt,
    this.lastSeen,
    this.firstSeen,
    this.agentId,
    this.gatewayId,
    this.model,
    this.riskLevel,
    this.tags = const {},
  });

  final String uid;
  final String? hostname;
  final String? name;
  final String? ip;
  final String? mac;
  final String? deviceType;
  final String? availabilityState;
  final bool? isAvailable;
  final bool? isActive;
  final bool? isManaged;
  final DateTime? availabilityChangedAt;
  final DateTime? lastSeen;
  final DateTime? firstSeen;
  final String? agentId;
  final String? gatewayId;
  final String? model;
  final String? riskLevel;
  final Map<String, String> tags;

  String get displayName {
    if (name != null && name!.isNotEmpty) return name!;
    if (hostname != null && hostname!.isNotEmpty) return hostname!;
    if (ip != null && ip!.isNotEmpty) return ip!;
    return uid;
  }

  DeviceKind get kind => classifyDeviceKind(deviceType);

  String? get site => tags['site'];

  /// Classifies device presence at [now].
  ///
  /// Uses `availability_changed_at` (falling back to `last_seen`) to mark
  /// unavailable or stale devices that have not been seen for more than 30 days.
  DevicePresence presenceAt(DateTime now) {
    final cutoff = now.toUtc().subtract(const Duration(days: 30));
    final reference = availabilityChangedAt ?? lastSeen;
    final state = availabilityState?.trim().toLowerCase();
    final isDown =
        state == 'unavailable' ||
        state == 'offline' ||
        (state == null && isAvailable == false);
    final isUp =
        state == 'available' ||
        state == 'online' ||
        (state == null && isAvailable == true);

    if (isDown) {
      if (reference != null && reference.toUtc().isBefore(cutoff)) {
        return DevicePresence.notSeenOver30Days;
      }
      return DevicePresence.offline;
    }
    if (isUp) {
      if (lastSeen != null && lastSeen!.toUtc().isBefore(cutoff)) {
        return DevicePresence.notSeenOver30Days;
      }
      return DevicePresence.online;
    }
    if (reference != null && reference.toUtc().isBefore(cutoff)) {
      return DevicePresence.notSeenOver30Days;
    }
    return DevicePresence.unknown;
  }

  factory DeviceRecord.fromJson(Map<String, Object?> json) {
    return DeviceRecord(
      uid: asStringOrEmpty(json['uid']),
      hostname: asString(json['hostname']),
      name: asString(json['name']),
      ip: asString(json['ip']),
      mac: asString(json['mac']),
      deviceType: asString(json['type']) ?? asString(json['device_type']),
      availabilityState:
          asString(json['availability_state']) ??
          asString(json['availability']),
      isAvailable: asBool(json['is_available']),
      isActive: asBool(json['is_active']),
      isManaged: asBool(json['is_managed']),
      availabilityChangedAt: asDateTime(json['availability_changed_at']),
      lastSeen:
          asDateTime(json['last_seen']) ?? asDateTime(json['last_seen_time']),
      firstSeen:
          asDateTime(json['first_seen']) ?? asDateTime(json['first_seen_time']),
      agentId: asString(json['agent_id']),
      gatewayId: asString(json['gateway_id']),
      model: asString(json['model']),
      riskLevel: asString(json['risk_level']),
      tags: asStringMap(json['tags']),
    );
  }

  /// Compact JSON payload that round-trips through [DeviceRecord.fromJson] for
  /// local fleet caching.
  Map<String, Object?> toCacheJson() => <String, Object?>{
    'uid': uid,
    if (hostname != null) 'hostname': hostname,
    if (name != null) 'name': name,
    if (ip != null) 'ip': ip,
    if (mac != null) 'mac': mac,
    if (deviceType != null) 'type': deviceType,
    if (availabilityState != null) 'availability_state': availabilityState,
    if (isAvailable != null) 'is_available': isAvailable,
    if (isActive != null) 'is_active': isActive,
    if (isManaged != null) 'is_managed': isManaged,
    if (availabilityChangedAt != null)
      'availability_changed_at': availabilityChangedAt!
          .toUtc()
          .toIso8601String(),
    if (lastSeen != null) 'last_seen': lastSeen!.toUtc().toIso8601String(),
    if (firstSeen != null) 'first_seen': firstSeen!.toUtc().toIso8601String(),
    if (agentId != null) 'agent_id': agentId,
    if (gatewayId != null) 'gateway_id': gatewayId,
    if (model != null) 'model': model,
    if (riskLevel != null) 'risk_level': riskLevel,
    if (tags.isNotEmpty) 'tags': tags,
  };
}

const Set<String> importantInterfaceKinds = {'wan', 'uplink', 'trunk'};

bool isImportantInterfaceKind(String? kind) =>
    kind != null && importantInterfaceKinds.contains(kind.trim().toLowerCase());

class InterfaceRecord {
  const InterfaceRecord({
    required this.deviceId,
    required this.interfaceUid,
    this.ifIndex,
    this.ifName,
    this.ifAlias,
    this.ifDescr,
    this.ifAdminStatus,
    this.ifOperStatus,
    this.speedBps,
    this.inErrors,
    this.outErrors,
    this.mtu,
    this.duplex,
    this.interfaceKind,
    this.favorited = false,
    this.ipAddresses = const [],
    this.timestamp,
    this.operStatusChangedAt,
  });

  final String deviceId;
  final String interfaceUid;
  final int? ifIndex;
  final String? ifName;
  final String? ifAlias;
  final String? ifDescr;
  final int? ifAdminStatus;
  final int? ifOperStatus;
  final BigInt? speedBps;
  final double? inErrors;
  final double? outErrors;
  final int? mtu;
  final String? duplex;
  final String? interfaceKind;
  final bool favorited;
  final List<String> ipAddresses;
  final DateTime? timestamp;
  final DateTime? operStatusChangedAt;

  bool get isAdminUp => ifAdminStatus == 1;
  bool get isOperUp => ifOperStatus == 1;
  bool get isUnexpectedlyDown => ifAdminStatus == 1 && ifOperStatus == 2;

  factory InterfaceRecord.fromJson(Map<String, Object?> json) {
    return InterfaceRecord(
      deviceId: asStringOrEmpty(json['device_id']),
      interfaceUid:
          asString(json['interface_uid']) ??
          asString(json['if_index']?.toString()) ??
          '',
      ifIndex: asInt(json['if_index']),
      ifName: asString(json['if_name']),
      ifAlias: asString(json['if_alias']),
      ifDescr: asString(json['if_descr']),
      ifAdminStatus: asInt(json['if_admin_status']),
      ifOperStatus: asInt(json['if_oper_status']),
      speedBps: asBigInt(json['speed_bps']) ?? asBigInt(json['if_speed']),
      inErrors: asDouble(json['in_errors']),
      outErrors: asDouble(json['out_errors']),
      mtu: asInt(json['mtu']),
      duplex: asString(json['duplex']),
      interfaceKind: asString(json['interface_kind']),
      favorited: asBool(json['favorited']) ?? false,
      ipAddresses: asStringList(json['ip_addresses']),
      timestamp: asDateTime(json['timestamp']),
      operStatusChangedAt: asDateTime(json['oper_status_changed_at']),
    );
  }
}

class CameraSourceRecord {
  const CameraSourceRecord({
    required this.id,
    required this.displayName,
    this.deviceUid,
    this.vendor,
    this.availabilityStatus,
    this.lifecycleState,
    this.lastActivityAt,
    this.lastEventAt,
    this.lastEventType,
  });

  final String id;
  final String displayName;
  final String? deviceUid;
  final String? vendor;
  final String? availabilityStatus;
  final String? lifecycleState;
  final DateTime? lastActivityAt;
  final DateTime? lastEventAt;
  final String? lastEventType;

  bool get isOnline {
    const ok = {'available', 'online', 'active', 'healthy'};
    return ok.contains(availabilityStatus?.trim().toLowerCase());
  }

  factory CameraSourceRecord.fromJson(Map<String, Object?> json) {
    return CameraSourceRecord(
      id: asStringOrEmpty(json['id']),
      displayName: asStringOrEmpty(json['display_name']),
      deviceUid: asString(json['device_uid']),
      vendor: asString(json['vendor']),
      availabilityStatus: asString(json['availability_status']),
      lifecycleState: asString(json['lifecycle_state']),
      lastActivityAt: asDateTime(json['last_activity_at']),
      lastEventAt: asDateTime(json['last_event_at']),
      lastEventType: asString(json['last_event_type']),
    );
  }
}
