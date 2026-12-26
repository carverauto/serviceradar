import 'dart:convert';
import 'dart:math';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../models/json_helpers.dart';

/// Maximum saved queries retained per `(installationId, userId)` pair.
const int maxSavedQueriesPerUser = 100;

/// Generates a random RFC 4122 version 4 UUID using a cryptographically secure
/// random number generator.
String generateUuidV4([Random? random]) {
  final rng = random ?? Random.secure();
  final bytes = List<int>.generate(16, (_) => rng.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  String hex(int start, int end) => bytes
      .sublist(start, end)
      .map((b) => b.toRadixString(16).padLeft(2, '0'))
      .join();
  return '${hex(0, 4)}-${hex(4, 6)}-${hex(6, 8)}-${hex(8, 10)}-${hex(10, 16)}';
}

/// Abstract key-value store backed by `flutter_secure_storage` in production
/// and an in-memory map in tests/scenarios.
abstract interface class SecureKeyValueStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
  Future<Map<String, String>> readAll();
}

class FlutterSecureKeyValueStore implements SecureKeyValueStore {
  const FlutterSecureKeyValueStore([
    this._storage = const FlutterSecureStorage(),
  ]);

  final FlutterSecureStorage _storage;

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);

  @override
  Future<void> delete(String key) => _storage.delete(key: key);

  @override
  Future<Map<String, String>> readAll() => _storage.readAll();
}

class InMemoryKeyValueStore implements SecureKeyValueStore {
  final Map<String, String> _data = {};

  @override
  Future<String?> read(String key) async => _data[key];

  @override
  Future<void> write(String key, String value) async {
    _data[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    _data.remove(key);
  }

  @override
  Future<Map<String, String>> readAll() async => Map.unmodifiable(_data);
}

class StoredTokens {
  const StoredTokens({
    required this.accessToken,
    this.refreshToken,
    this.expiresAt,
  });

  final String accessToken;
  final String? refreshToken;
  final DateTime? expiresAt;

  Map<String, Object?> toJson() => {
    'access_token': accessToken,
    'refresh_token': refreshToken,
    'expires_at': expiresAt?.toUtc().toIso8601String(),
  };

  static StoredTokens? tryFromJson(Object? decoded) {
    final map = asJsonMap(decoded);
    if (map == null) return null;
    final accessToken = asString(map['access_token']);
    if (accessToken == null || accessToken.isEmpty) return null;
    return StoredTokens(
      accessToken: accessToken,
      refreshToken: asString(map['refresh_token']),
      expiresAt: asDateTime(map['expires_at']),
    );
  }
}

class SavedQuery {
  const SavedQuery({
    required this.id,
    required this.title,
    required this.query,
    required this.savedAt,
  });

  final String id;
  final String title;
  final String query;
  final DateTime savedAt;

  Map<String, Object?> toJson() => {
    'id': id,
    'title': title,
    'query': query,
    'saved_at': savedAt.toUtc().toIso8601String(),
  };

  static SavedQuery? tryFromJson(Object? decoded) {
    final map = asJsonMap(decoded);
    if (map == null) return null;
    final id = asString(map['id']);
    final title = asString(map['title']);
    final query = asString(map['query']);
    if (id == null || title == null || query == null) return null;
    return SavedQuery(
      id: id,
      title: title,
      query: query,
      savedAt: asDateTime(map['saved_at']) ?? DateTime.utc(2026),
    );
  }
}

class HomeDashboardChoice {
  const HomeDashboardChoice({
    required this.id,
    required this.type,
    required this.title,
  });

  final String id;
  final String type;
  final String title;

  Map<String, Object?> toJson() => {'id': id, 'type': type, 'title': title};

  static HomeDashboardChoice? tryFromJson(Object? decoded) {
    final map = asJsonMap(decoded);
    if (map == null) return null;
    final id = asString(map['id']);
    if (id == null || id.isEmpty) return null;
    return HomeDashboardChoice(
      id: id,
      type: asString(map['type']) ?? 'authored',
      title: asString(map['title']) ?? '',
    );
  }
}

class InstallationRecord {
  const InstallationRecord({
    required this.id,
    required this.serverAddress,
    required this.displayName,
    this.lastUserId,
    this.homeDashboard,
  });

  final String id;
  final String serverAddress;
  final String displayName;
  final String? lastUserId;
  final HomeDashboardChoice? homeDashboard;

  InstallationRecord copyWith({
    String? serverAddress,
    String? displayName,
    String? lastUserId,
    HomeDashboardChoice? homeDashboard,
    bool clearHomeDashboard = false,
  }) {
    return InstallationRecord(
      id: id,
      serverAddress: serverAddress ?? this.serverAddress,
      displayName: displayName ?? this.displayName,
      lastUserId: lastUserId ?? this.lastUserId,
      homeDashboard: clearHomeDashboard
          ? null
          : (homeDashboard ?? this.homeDashboard),
    );
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'server_address': serverAddress,
    'display_name': displayName,
    'last_user_id': lastUserId,
    'home_dashboard': homeDashboard?.toJson(),
  };

  static InstallationRecord? tryFromJson(Object? decoded) {
    final map = asJsonMap(decoded);
    if (map == null) return null;
    final id = asString(map['id']);
    final address = asString(map['server_address']);
    if (id == null || id.isEmpty || address == null || address.isEmpty) {
      return null;
    }
    return InstallationRecord(
      id: id,
      serverAddress: address,
      displayName: asString(map['display_name']) ?? address,
      lastUserId: asString(map['last_user_id']),
      homeDashboard: HomeDashboardChoice.tryFromJson(map['home_dashboard']),
    );
  }
}

/// Persists multiple ServiceRadar installations, tokens, saved queries, home
/// dashboard choices, and the app-lock timeout.
class InstallationStore {
  InstallationStore(this._store);

  final SecureKeyValueStore _store;

  static const _installationsKey = 'sr.installations';
  static const _activeIdKey = 'sr.active_installation_id';
  static const _lockTimeoutKey = 'sr.lock_timeout_seconds';

  static String _tokensKey(String installationId) =>
      'sr.tokens.$installationId';
  static String _queriesKey(String installationId, String userId) =>
      'sr.saved_queries.$installationId.$userId';
  static String _starredDevicesKey(String installationId) =>
      'sr.starred_devices.$installationId';
  static String _starredCamerasKey(String installationId) =>
      'sr.starred_cameras.$installationId';
  static String _deviceFleetCacheKey(String installationId) =>
      'sr.device_fleet_cache.$installationId';
  static String _cameraFleetCacheKey(String installationId) =>
      'sr.camera_fleet_cache.$installationId';

  Future<List<InstallationRecord>> loadInstallations() async {
    final raw = await _store.read(_installationsKey);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      final items = <InstallationRecord>[];
      for (final entry in asJsonList(decoded)) {
        final rec = InstallationRecord.tryFromJson(entry);
        if (rec != null) items.add(rec);
      }
      return List.unmodifiable(items);
    } on FormatException {
      return const [];
    }
  }

  Future<void> _saveInstallations(List<InstallationRecord> records) =>
      _store.write(
        _installationsKey,
        jsonEncode([for (final r in records) r.toJson()]),
      );

  /// Adds or updates an installation identified by [serverAddress], assigning a
  /// new random UUID when first saved.
  Future<InstallationRecord> upsertInstallation({
    required String serverAddress,
    String? displayName,
    String? id,
  }) async {
    final existing = List<InstallationRecord>.of(await loadInstallations());
    final index = existing.indexWhere(
      (item) =>
          (id != null && item.id == id) || item.serverAddress == serverAddress,
    );
    final InstallationRecord record;
    if (index >= 0) {
      record = existing[index].copyWith(
        serverAddress: serverAddress,
        displayName: displayName ?? existing[index].displayName,
      );
      existing[index] = record;
    } else {
      record = InstallationRecord(
        id: id ?? generateUuidV4(),
        serverAddress: serverAddress,
        displayName: displayName ?? serverAddress,
      );
      existing.add(record);
    }
    await _saveInstallations(existing);
    await _store.write(_activeIdKey, record.id);
    return record;
  }

  Future<void> updateInstallation(InstallationRecord updated) async {
    final existing = List<InstallationRecord>.of(await loadInstallations());
    final index = existing.indexWhere((item) => item.id == updated.id);
    if (index >= 0) {
      existing[index] = updated;
      await _saveInstallations(existing);
    }
  }

  Future<String?> loadActiveInstallationId() => _store.read(_activeIdKey);

  Future<void> setActiveInstallationId(String? id) async {
    if (id == null) {
      await _store.delete(_activeIdKey);
    } else {
      await _store.write(_activeIdKey, id);
    }
  }

  Future<InstallationRecord?> loadActiveInstallation() async {
    final activeId = await loadActiveInstallationId();
    if (activeId == null) return null;
    final list = await loadInstallations();
    for (final rec in list) {
      if (rec.id == activeId) return rec;
    }
    return null;
  }

  Future<StoredTokens?> loadTokens(String installationId) async {
    final raw = await _store.read(_tokensKey(installationId));
    if (raw == null || raw.isEmpty) return null;
    try {
      return StoredTokens.tryFromJson(jsonDecode(raw));
    } on FormatException {
      return null;
    }
  }

  Future<void> saveTokens(String installationId, StoredTokens tokens) =>
      _store.write(_tokensKey(installationId), jsonEncode(tokens.toJson()));

  /// Wipes tokens and cached fleet inventory on session expiry, retaining
  /// saved queries, starred items, and the server entry.
  Future<void> clearTokensOnly(String installationId) async {
    await _store.delete(_tokensKey(installationId));
    await clearCachedFleets(installationId);
  }

  /// Always wipes tokens, starred devices, starred cameras, cached device
  /// fleet, cached camera fleet, and saved queries for [installationId], even
  /// if stored values are unreadable/corrupted.
  Future<void> wipeForSignOut(String installationId) async {
    await _store.delete(_tokensKey(installationId));
    await _store.delete(_starredDevicesKey(installationId));
    await _store.delete(_starredCamerasKey(installationId));
    await clearCachedFleets(installationId);
    final Iterable<String> keys;
    try {
      keys = (await _store.readAll()).keys;
    } on Object {
      return;
    }
    final prefix = 'sr.saved_queries.$installationId.';
    for (final key in keys) {
      if (key.startsWith(prefix)) {
        await _store.delete(key);
      }
    }
  }

  /// Removes the installation completely and wipes tokens, cache, and queries.
  Future<void> removeInstallation(String installationId) async {
    await wipeForSignOut(installationId);
    final existing = await loadInstallations();
    final next = [
      for (final item in existing)
        if (item.id != installationId) item,
    ];
    await _saveInstallations(next);
    if (await loadActiveInstallationId() == installationId) {
      await setActiveInstallationId(next.isEmpty ? null : next.first.id);
    }
  }

  Future<List<SavedQuery>> loadSavedQueries(
    String installationId,
    String userId,
  ) async {
    final raw = await _store.read(_queriesKey(installationId, userId));
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      final queries = <SavedQuery>[];
      for (final entry in asJsonList(decoded)) {
        final q = SavedQuery.tryFromJson(entry);
        if (q != null) queries.add(q);
      }
      return List.unmodifiable(queries);
    } on FormatException {
      return const [];
    }
  }

  /// Saves a query for `(installationId, userId)`, capped at
  /// [maxSavedQueriesPerUser] entries (oldest evicted when full).
  Future<List<SavedQuery>> saveQuery(
    String installationId,
    String userId,
    SavedQuery query,
  ) async {
    final existing = List<SavedQuery>.of(
      await loadSavedQueries(installationId, userId),
    );
    existing.removeWhere((item) => item.id == query.id);
    existing.insert(0, query);
    if (existing.length > maxSavedQueriesPerUser) {
      existing.removeRange(maxSavedQueriesPerUser, existing.length);
    }
    await _store.write(
      _queriesKey(installationId, userId),
      jsonEncode([for (final q in existing) q.toJson()]),
    );
    return List.unmodifiable(existing);
  }

  Future<void> deleteSavedQuery(
    String installationId,
    String userId,
    String queryId,
  ) async {
    final existing = List<SavedQuery>.of(
      await loadSavedQueries(installationId, userId),
    );
    existing.removeWhere((item) => item.id == queryId);
    await _store.write(
      _queriesKey(installationId, userId),
      jsonEncode([for (final q in existing) q.toJson()]),
    );
  }

  Future<void> setHomeDashboard(
    String installationId,
    HomeDashboardChoice? choice,
  ) async {
    final existing = await loadInstallations();
    final match = existing.where((e) => e.id == installationId).firstOrNull;
    if (match == null) return;
    await updateInstallation(
      choice == null
          ? match.copyWith(clearHomeDashboard: true)
          : match.copyWith(homeDashboard: choice),
    );
  }

  Future<Set<String>> loadStarredDeviceUids(String installationId) async {
    final raw = await _store.read(_starredDevicesKey(installationId));
    if (raw == null || raw.isEmpty) return const <String>{};
    try {
      return Set<String>.unmodifiable(<String>{
        for (final entry in asJsonList(jsonDecode(raw)))
          if (entry is String && entry.isNotEmpty) entry,
      });
    } on FormatException {
      return const <String>{};
    }
  }

  Future<Set<String>> setDeviceStarred(
    String installationId,
    String deviceUid, {
    required bool starred,
  }) async {
    final next = <String>{...await loadStarredDeviceUids(installationId)};
    if (starred) {
      next.add(deviceUid);
    } else {
      next.remove(deviceUid);
    }
    if (next.isEmpty) {
      await _store.delete(_starredDevicesKey(installationId));
    } else {
      await _store.write(
        _starredDevicesKey(installationId),
        jsonEncode(next.toList()..sort()),
      );
    }
    return Set<String>.unmodifiable(next);
  }

  Future<Set<String>> loadStarredCameraIds(String installationId) async {
    final raw = await _store.read(_starredCamerasKey(installationId));
    if (raw == null || raw.isEmpty) return const <String>{};
    try {
      return Set<String>.unmodifiable(<String>{
        for (final entry in asJsonList(jsonDecode(raw)))
          if (entry is String && entry.isNotEmpty) entry,
      });
    } on FormatException {
      return const <String>{};
    }
  }

  Future<Set<String>> saveStarredCameraIds(
    String installationId,
    Set<String> cameraIds,
  ) async {
    final cleaned = <String>{
      for (final id in cameraIds)
        if (id.isNotEmpty) id,
    };
    if (cleaned.isEmpty) {
      await _store.delete(_starredCamerasKey(installationId));
      return const <String>{};
    }
    final sorted = cleaned.toList()..sort();
    await _store.write(_starredCamerasKey(installationId), jsonEncode(sorted));
    return Set<String>.unmodifiable(cleaned);
  }

  Future<Set<String>> toggleStarredCameraId(
    String installationId,
    String cameraId,
  ) async {
    final next = <String>{...await loadStarredCameraIds(installationId)};
    if (!next.remove(cameraId) && cameraId.isNotEmpty) {
      next.add(cameraId);
    }
    return saveStarredCameraIds(installationId, next);
  }

  /// Persisted fleet snapshots older than this are discarded on load.
  static const fleetCacheMaxAge = Duration(hours: 24);

  Future<({Map<String, Object?> snapshot, DateTime cachedAt})?>
  loadCachedDeviceFleet(String installationId, {DateTime? now}) =>
      _loadFleetCache(_deviceFleetCacheKey(installationId), now);

  Future<void> saveCachedDeviceFleet(
    String installationId,
    Map<String, Object?> snapshot, {
    required DateTime cachedAt,
  }) =>
      _saveFleetCache(_deviceFleetCacheKey(installationId), snapshot, cachedAt);

  Future<void> clearCachedDeviceFleet(String installationId) =>
      _store.delete(_deviceFleetCacheKey(installationId));

  Future<({Map<String, Object?> snapshot, DateTime cachedAt})?>
  loadCachedCameraFleet(String installationId, {DateTime? now}) =>
      _loadFleetCache(_cameraFleetCacheKey(installationId), now);

  Future<void> saveCachedCameraFleet(
    String installationId,
    Map<String, Object?> snapshot, {
    required DateTime cachedAt,
  }) =>
      _saveFleetCache(_cameraFleetCacheKey(installationId), snapshot, cachedAt);

  Future<void> clearCachedCameraFleet(String installationId) =>
      _store.delete(_cameraFleetCacheKey(installationId));

  /// Deletes both persisted fleet snapshots for [installationId].
  Future<void> clearCachedFleets(String installationId) async {
    await clearCachedDeviceFleet(installationId);
    await clearCachedCameraFleet(installationId);
  }

  Future<({Map<String, Object?> snapshot, DateTime cachedAt})?> _loadFleetCache(
    String key,
    DateTime? now,
  ) async {
    final raw = await _store.read(key);
    if (raw == null || raw.isEmpty) return null;
    final ({Map<String, Object?> snapshot, DateTime cachedAt})? entry;
    try {
      final decoded = asJsonMap(jsonDecode(raw));
      final cachedAt = asDateTime(decoded?['cached_at']);
      final snapshot = asJsonMap(decoded?['snapshot']);
      entry = (cachedAt == null || snapshot == null)
          ? null
          : (snapshot: snapshot, cachedAt: cachedAt);
    } on FormatException {
      return null;
    }
    if (entry == null) return null;
    final age = (now ?? DateTime.now()).toUtc().difference(
      entry.cachedAt.toUtc(),
    );
    if (age > fleetCacheMaxAge) {
      await _store.delete(key);
      return null;
    }
    return entry;
  }

  Future<void> _saveFleetCache(
    String key,
    Map<String, Object?> snapshot,
    DateTime cachedAt,
  ) => _store.write(
    key,
    jsonEncode(<String, Object?>{
      'cached_at': cachedAt.toUtc().toIso8601String(),
      'snapshot': snapshot,
    }),
  );

  Future<int?> loadLockTimeoutSeconds() async {
    final raw = await _store.read(_lockTimeoutKey);
    if (raw == null || raw.isEmpty) return null;
    final seconds = int.tryParse(raw);
    return (seconds == null || seconds < 0) ? 0 : seconds;
  }

  Future<void> saveLockTimeoutSeconds(int? seconds) async {
    if (seconds == null) {
      await _store.delete(_lockTimeoutKey);
    } else {
      await _store.write(_lockTimeoutKey, '$seconds');
    }
  }
}
