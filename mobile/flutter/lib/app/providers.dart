import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_web_auth_2/flutter_web_auth_2.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/features/home/home_state_model.dart';

/// Production browser OAuth launcher backed by `flutter_web_auth_2`.
class FlutterWebAuth2BrowserLauncher implements OAuthBrowserLauncher {
  const FlutterWebAuth2BrowserLauncher({
    this.callbackUrlScheme = 'com.serviceradar.mobile',
  });

  final String callbackUrlScheme;

  @override
  Future<BrowserAuthResult> authorize(Uri authorizationUri) async {
    try {
      final resultUrl = await FlutterWebAuth2.authenticate(
        url: authorizationUri.toString(),
        callbackUrlScheme: callbackUrlScheme,
      );
      final parsed = Uri.tryParse(resultUrl);
      if (parsed == null) return const BrowserAuthRefused();
      final error = parsed.queryParameters['error'];
      if (error != null && error.isNotEmpty) {
        return const BrowserAuthRefused();
      }
      final code = parsed.queryParameters['code'];
      final state = parsed.queryParameters['state'];
      if (code == null || code.isEmpty || state == null || state.isEmpty) {
        return const BrowserAuthClosed();
      }
      return BrowserAuthApproved(code: code, state: state);
    } on Object {
      return const BrowserAuthClosed();
    }
  }
}

// ---- Core infrastructure providers ----

final clockProvider = Provider<Clock>((ref) => const SystemClock());

final secureKeyValueStoreProvider = Provider<SecureKeyValueStore>(
  (ref) => const FlutterSecureKeyValueStore(),
);

final installationStoreProvider = Provider<InstallationStore>(
  (ref) => InstallationStore(ref.watch(secureKeyValueStoreProvider)),
);

final deviceAuthProvider = Provider<DeviceAuthProvider>(
  (ref) => LocalAuthDeviceAuthProvider(),
);

final appLockControllerProvider = Provider<AppLockController>((ref) {
  return AppLockController(
    authProvider: ref.watch(deviceAuthProvider),
    clock: ref.watch(clockProvider),
  );
});

final mobileHttpClientProvider = Provider<MobileHttpClient>((ref) {
  final client = createPlatformHttpClient();
  ref.onDispose(client.close);
  return client;
});

final oauthBrowserLauncherProvider = Provider<OAuthBrowserLauncher>(
  (ref) => const FlutterWebAuth2BrowserLauncher(),
);

/// API client wired through [AppLockController.runWhenUnlocked] so a locked app
/// sends zero network requests.
final serviceRadarApiProvider = Provider<ServiceRadarApi>((ref) {
  final lock = ref.watch(appLockControllerProvider);
  final clock = ref.watch(clockProvider);
  return ServiceRadarApi(
    httpClient: ref.watch(mobileHttpClientProvider),
    requestGate: lock.runWhenUnlocked,
    now: clock.now,
  );
});

final oauthSessionManagerProvider = Provider<OAuthSessionManager>((ref) {
  return OAuthSessionManager(
    api: ref.watch(serviceRadarApiProvider),
    store: ref.watch(installationStoreProvider),
    clock: ref.watch(clockProvider),
  );
});

// ---- App lock reactive state ----

class AppLockSnapshot {
  const AppLockSnapshot({this.isLocked = false, this.timeoutSeconds});

  final bool isLocked;
  final int? timeoutSeconds;

  bool get isEnabled => timeoutSeconds != null;
}

class AppLockStateNotifier extends Notifier<AppLockSnapshot> {
  @override
  AppLockSnapshot build() {
    final controller = ref.watch(appLockControllerProvider);
    return AppLockSnapshot(
      isLocked: controller.isLocked,
      timeoutSeconds: controller.lockAfterSeconds,
    );
  }

  Future<void> loadPersistedTimeout() async {
    final store = ref.read(installationStoreProvider);
    final controller = ref.read(appLockControllerProvider);
    final timeout = await store.loadLockTimeoutSeconds();
    controller.setLockAfterSeconds(timeout);
    state = AppLockSnapshot(
      isLocked: controller.isLocked,
      timeoutSeconds: controller.lockAfterSeconds,
    );
  }

  Future<void> setTimeoutSeconds(int? seconds) async {
    final controller = ref.read(appLockControllerProvider);
    final store = ref.read(installationStoreProvider);
    controller.setLockAfterSeconds(seconds);
    await store.saveLockTimeoutSeconds(seconds);
    state = AppLockSnapshot(
      isLocked: controller.isLocked,
      timeoutSeconds: controller.lockAfterSeconds,
    );
  }

  void lock() {
    final controller = ref.read(appLockControllerProvider);
    controller.lock();
    state = AppLockSnapshot(
      isLocked: controller.isLocked,
      timeoutSeconds: controller.lockAfterSeconds,
    );
  }

  void onBackground([DateTime? at]) {
    ref.read(appLockControllerProvider).onBackground(at);
  }

  bool onForeground([DateTime? at, Duration? explicitElapsed]) {
    final controller = ref.read(appLockControllerProvider);
    final locked = controller.onForeground(at, explicitElapsed);
    state = AppLockSnapshot(
      isLocked: locked,
      timeoutSeconds: controller.lockAfterSeconds,
    );
    return locked;
  }

  void onRestart() {
    final controller = ref.read(appLockControllerProvider);
    controller.onRestart();
    state = AppLockSnapshot(
      isLocked: controller.isLocked,
      timeoutSeconds: controller.lockAfterSeconds,
    );
  }

  Future<bool> unlock({String reason = 'Unlock ServiceRadar'}) async {
    final controller = ref.read(appLockControllerProvider);
    final ok = await controller.unlock(reason: reason);
    state = AppLockSnapshot(
      isLocked: controller.isLocked,
      timeoutSeconds: controller.lockAfterSeconds,
    );
    return ok;
  }
}

final appLockStateProvider =
    NotifierProvider<AppLockStateNotifier, AppLockSnapshot>(
      AppLockStateNotifier.new,
    );

// ---- Installations & bootstrap ----

class InstallationsState {
  const InstallationsState({this.installations = const [], this.activeId});

  final List<InstallationRecord> installations;
  final String? activeId;

  InstallationRecord? get active {
    final id = activeId;
    if (id == null) return null;
    for (final rec in installations) {
      if (rec.id == id) return rec;
    }
    return null;
  }
}

class InstallationsNotifier extends AsyncNotifier<InstallationsState> {
  @override
  Future<InstallationsState> build() async {
    final store = ref.watch(installationStoreProvider);
    final list = await store.loadInstallations();
    final activeId = await store.loadActiveInstallationId();
    return InstallationsState(installations: list, activeId: activeId);
  }

  Future<void> reload() async {
    final store = ref.read(installationStoreProvider);
    final list = await store.loadInstallations();
    final activeId = await store.loadActiveInstallationId();
    state = AsyncData(
      InstallationsState(installations: list, activeId: activeId),
    );
  }

  Future<void> select(String installationId) async {
    final store = ref.read(installationStoreProvider);
    await store.setActiveInstallationId(installationId);
    await reload();
    ref.invalidate(bootstrapProvider);
  }

  Future<InstallationRecord> upsert({
    required String serverAddress,
    String? displayName,
    String? id,
  }) async {
    final store = ref.read(installationStoreProvider);
    final rec = await store.upsertInstallation(
      serverAddress: serverAddress,
      displayName: displayName,
      id: id,
    );
    await reload();
    return rec;
  }

  Future<void> remove(String installationId) async {
    final store = ref.read(installationStoreProvider);
    await store.removeInstallation(installationId);
    await reload();
    ref.invalidate(bootstrapProvider);
  }

  Future<void> setHomeDashboard(HomeDashboardChoice? choice) async {
    final active = state.value?.active;
    if (active == null) return;
    final store = ref.read(installationStoreProvider);
    await store.setHomeDashboard(active.id, choice);
    await reload();
  }
}

final installationsProvider =
    AsyncNotifierProvider<InstallationsNotifier, InstallationsState>(
      InstallationsNotifier.new,
    );

final activeInstallationProvider = Provider<InstallationRecord?>((ref) {
  return ref.watch(installationsProvider).value?.active;
});

class BootstrapNotifier extends AsyncNotifier<BootstrapInfo?> {
  @override
  Future<BootstrapInfo?> build() async {
    final lock = ref.watch(appLockStateProvider);
    if (lock.isLocked) return null;

    final installation = ref.watch(activeInstallationProvider);
    if (installation == null) return null;

    final store = ref.watch(installationStoreProvider);
    final tokens = await store.loadTokens(installation.id);
    if (tokens == null) return null;

    final baseUri = ServiceRadarApi.normalizeServerAddress(
      installation.serverAddress,
    );
    if (baseUri == null) return null;

    final api = ref.watch(serviceRadarApiProvider);
    try {
      return await api.getBootstrap(
        baseUri: baseUri,
        accessToken: tokens.accessToken,
      );
    } on MobileHttpException {
      return null;
    }
  }

  Future<void> refresh() async {
    if (ref.read(appLockStateProvider).isLocked) return;
    ref.invalidateSelf();
    await future;
  }
}

final bootstrapProvider =
    AsyncNotifierProvider<BootstrapNotifier, BootstrapInfo?>(
      BootstrapNotifier.new,
    );

final homeDashboardChoiceProvider = Provider<HomeDashboardChoice?>((ref) {
  final active = ref.watch(activeInstallationProvider);
  if (active?.homeDashboard != null) return active!.homeDashboard;
  final bootstrapHome = ref.watch(bootstrapProvider).value?.homeDashboard;
  if (bootstrapHome == null) return null;
  return HomeDashboardChoice(
    id: bootstrapHome.id,
    type: bootstrapHome.type,
    title: bootstrapHome.title,
  );
});

// ---- Alerts state & controller ----

enum AlertFilter { open, unacknowledged, acknowledged, snoozed }

class PendingBatchAck {
  const PendingBatchAck({required this.alertIds, required this.previousAlerts});

  final List<String> alertIds;
  final List<AlertRecord> previousAlerts;
}

class AlertsState {
  const AlertsState({
    this.alerts = const [],
    this.filter = AlertFilter.open,
    this.isLoading = false,
    this.isRefreshing = false,
    this.error,
    this.lastUpdatedAt,
    this.isOffline = false,
    this.serverName = 'This server',
    this.routeMissingBannerVisible = false,
    this.notice,
    this.pendingBatchAck,
    this.devicePresenceByUid = const {},
  });

  final List<AlertRecord> alerts;
  final AlertFilter filter;
  final bool isLoading;
  final bool isRefreshing;
  final String? error;
  final DateTime? lastUpdatedAt;
  final bool isOffline;
  final String serverName;
  final bool routeMissingBannerVisible;
  final String? notice;
  final PendingBatchAck? pendingBatchAck;
  final Map<String, DevicePresence> devicePresenceByUid;

  /// All open alerts (**including acknowledged**), sorted `severity:desc`.
  List<AlertRecord> get openAlerts {
    final items = [
      for (final a in alerts)
        if (a.isOpen) a,
    ];
    items.sort(_compareAlerts);
    return items;
  }

  int get openAlertCount => openAlerts.length;

  /// Open alerts not yet acknowledged and not currently snoozed.
  List<AlertRecord> unacknowledgedAlertsAt(DateTime now) {
    final items = [
      for (final a in openAlerts)
        if (a.status.isUnacknowledgedOpen && !a.isSnoozedAt(now)) a,
    ];
    items.sort(_compareAlerts);
    return items;
  }

  int unacknowledgedCountAt(DateTime now) => unacknowledgedAlertsAt(now).length;

  List<AlertRecord> criticalUnacknowledgedAt(DateTime now) {
    final items = [
      for (final a in openAlerts)
        if (a.status.isUnacknowledgedOpen &&
            !a.isSnoozedAt(now) &&
            a.severity.isHighPriority)
          a,
    ];
    items.sort(_compareAlerts);
    return items;
  }

  List<AlertRecord> filteredAt(DateTime now) {
    return switch (filter) {
      AlertFilter.open => openAlerts,
      AlertFilter.unacknowledged => [
        for (final a in openAlerts)
          if (a.status.isUnacknowledgedOpen && !a.isSnoozedAt(now)) a,
      ],
      AlertFilter.acknowledged => [
        for (final a in openAlerts)
          if (a.status == AlertStatus.acknowledged && !a.isSnoozedAt(now)) a,
      ],
      AlertFilter.snoozed => [
        for (final a in openAlerts)
          if (a.isSnoozedAt(now)) a,
      ],
    };
  }

  AlertRecord? findById(String id) {
    for (final a in alerts) {
      if (a.id == id) return a;
    }
    return null;
  }

  DevicePresence devicePresenceFor(String? deviceUid) {
    if (deviceUid == null || deviceUid.isEmpty) return DevicePresence.unknown;
    return devicePresenceByUid[deviceUid] ?? DevicePresence.unknown;
  }

  AlertsState copyWith({
    List<AlertRecord>? alerts,
    AlertFilter? filter,
    bool? isLoading,
    bool? isRefreshing,
    String? error,
    bool clearError = false,
    DateTime? lastUpdatedAt,
    bool? isOffline,
    String? serverName,
    bool? routeMissingBannerVisible,
    String? notice,
    bool clearNotice = false,
    PendingBatchAck? pendingBatchAck,
    bool clearPendingBatchAck = false,
    Map<String, DevicePresence>? devicePresenceByUid,
  }) {
    return AlertsState(
      alerts: alerts ?? this.alerts,
      filter: filter ?? this.filter,
      isLoading: isLoading ?? this.isLoading,
      isRefreshing: isRefreshing ?? this.isRefreshing,
      error: clearError ? null : (error ?? this.error),
      lastUpdatedAt: lastUpdatedAt ?? this.lastUpdatedAt,
      isOffline: isOffline ?? this.isOffline,
      serverName: serverName ?? this.serverName,
      routeMissingBannerVisible:
          routeMissingBannerVisible ?? this.routeMissingBannerVisible,
      notice: clearNotice ? null : (notice ?? this.notice),
      pendingBatchAck: clearPendingBatchAck
          ? null
          : (pendingBatchAck ?? this.pendingBatchAck),
      devicePresenceByUid: devicePresenceByUid ?? this.devicePresenceByUid,
    );
  }
}

int _compareAlerts(AlertRecord a, AlertRecord b) {
  final sev = a.severity.compareTo(b.severity);
  if (sev != 0) return sev;
  final aTime = a.triggeredAt;
  final bTime = b.triggeredAt;
  if (aTime != null && bTime != null) {
    final cmp = bTime.compareTo(aTime);
    if (cmp != 0) return cmp;
  }
  return a.id.compareTo(b.id);
}

AlertRecord _withStatus(
  AlertRecord a, {
  AlertStatus? status,
  DateTime? acknowledgedAt,
  DateTime? snoozeUntil,
  bool clearSnooze = false,
  DateTime? resolvedAt,
  String? resolutionNote,
}) {
  return AlertRecord(
    id: a.id,
    title: a.title,
    severity: a.severity,
    status: status ?? a.status,
    description: a.description,
    deviceUid: a.deviceUid,
    agentUid: a.agentUid,
    sourceType: a.sourceType,
    sourceId: a.sourceId,
    metricName: a.metricName,
    metricValue: a.metricValue,
    thresholdValue: a.thresholdValue,
    comparison: a.comparison,
    triggeredAt: a.triggeredAt,
    escalatedAt: a.escalatedAt,
    escalationReason: a.escalationReason,
    acknowledgedAt: acknowledgedAt ?? a.acknowledgedAt,
    acknowledgedBy: a.acknowledgedBy,
    snoozeUntil: clearSnooze ? null : (snoozeUntil ?? a.snoozeUntil),
    resolvedAt: resolvedAt ?? a.resolvedAt,
    resolvedBy: a.resolvedBy,
    resolutionNote: resolutionNote ?? a.resolutionNote,
    tags: a.tags,
    metadata: a.metadata,
  );
}

class AlertsController extends Notifier<AlertsState> {
  @override
  AlertsState build() => const AlertsState();

  void setFilter(AlertFilter filter) {
    state = state.copyWith(filter: filter);
  }

  void dismissNotice() {
    state = state.copyWith(clearNotice: true);
  }

  void dismissRouteMissingBanner() {
    state = state.copyWith(routeMissingBannerVisible: false);
  }

  Future<void> refresh() async {
    if (ref.read(appLockStateProvider).isLocked) return;
    final installation = ref.read(activeInstallationProvider);
    if (installation == null) return;

    final store = ref.read(installationStoreProvider);
    final api = ref.read(serviceRadarApiProvider);
    final clock = ref.read(clockProvider);
    final baseUri = ServiceRadarApi.normalizeServerAddress(
      installation.serverAddress,
    );
    final tokens = await store.loadTokens(installation.id);
    if (baseUri == null || tokens == null) return;

    state = state.copyWith(
      isRefreshing: true,
      isLoading: state.alerts.isEmpty,
      clearError: true,
      serverName: installation.displayName,
    );

    try {
      final result = await api.runSrqlQuery(
        baseUri: baseUri,
        accessToken: tokens.accessToken,
        query: SrqlQueryBuilder.openAlerts(limit: 100),
      );
      final parsed = [
        for (final row in result.results) AlertRecord.fromJson(row),
      ]..sort(_compareAlerts);

      state = state.copyWith(
        alerts: parsed,
        isLoading: false,
        isRefreshing: false,
        isOffline: false,
        lastUpdatedAt: clock.now(),
        clearError: true,
      );
    } on MobileHttpException catch (err) {
      state = state.copyWith(
        isLoading: false,
        isRefreshing: false,
        isOffline:
            err.kind == MobileHttpErrorKind.offline ||
            err.kind == MobileHttpErrorKind.timeout,
        error: err.userMessage,
      );
    }
  }

  /// Optimistically marks [alertIds] acknowledged and waits for the 5-second
  /// [ShiftUndoBar] countdown before calling [commitBatchAck].
  void stageBatchAck(List<String> alertIds) {
    if (alertIds.isEmpty) return;
    final now = ref.read(clockProvider).now();
    final idSet = alertIds.toSet();
    final previous = List<AlertRecord>.of(state.alerts);
    final updated = [
      for (final alert in state.alerts)
        if (idSet.contains(alert.id) && alert.status.isUnacknowledgedOpen)
          _withStatus(
            alert,
            status: AlertStatus.acknowledged,
            acknowledgedAt: now,
          )
        else
          alert,
    ];
    state = state.copyWith(
      alerts: updated,
      pendingBatchAck: PendingBatchAck(
        alertIds: List.unmodifiable(alertIds),
        previousAlerts: previous,
      ),
      clearNotice: true,
      routeMissingBannerVisible: false,
    );
  }

  /// Reverts the staged batch acknowledge before it is sent to the server.
  void undoBatchAck() {
    final pending = state.pendingBatchAck;
    if (pending == null) return;
    state = state.copyWith(
      alerts: pending.previousAlerts,
      clearPendingBatchAck: true,
    );
  }

  /// Commits a staged (or explicit) batch acknowledge against the server.
  ///
  /// - Shows [ShiftAlert404Banner] at most ONCE per batch if the server lacks
  ///   the mobile alert action route, keeping alerts unacknowledged.
  /// - Reloads and shows a plain notice if any alert was genuinely deleted.
  /// - Shows a partial summary when only some alerts succeed.
  Future<void> commitBatchAck([List<String>? explicitIds]) async {
    final pending = state.pendingBatchAck;
    final targetIds = explicitIds ?? pending?.alertIds ?? const [];
    final rollbackAlerts = pending?.previousAlerts ?? state.alerts;

    state = state.copyWith(clearPendingBatchAck: true);
    if (targetIds.isEmpty) return;

    if (ref.read(appLockStateProvider).isLocked) {
      state = state.copyWith(alerts: rollbackAlerts);
      return;
    }

    final installation = ref.read(activeInstallationProvider);
    final store = ref.read(installationStoreProvider);
    final api = ref.read(serviceRadarApiProvider);
    final baseUri = installation == null
        ? null
        : ServiceRadarApi.normalizeServerAddress(installation.serverAddress);
    final tokens = installation == null
        ? null
        : await store.loadTokens(installation.id);

    if (baseUri == null || tokens == null) {
      state = state.copyWith(alerts: rollbackAlerts);
      return;
    }

    var acknowledged = 0;
    var failed = 0;
    var routeMissing = false;
    var anyDeleted = false;
    final currentMap = {for (final a in rollbackAlerts) a.id: a};

    for (final id in targetIds) {
      if (routeMissing) {
        failed++;
        continue;
      }
      try {
        final result = await api.alertAction(
          baseUri: baseUri,
          accessToken: tokens.accessToken,
          alertId: id,
          action: AlertActionType.acknowledge,
        );
        switch (result) {
          case AlertActionApplied(:final alert):
            currentMap[alert.id] = alert;
            acknowledged++;
          case AlertActionNotFound(kind: AlertNotFoundKind.routeMissing):
            routeMissing = true;
            failed++;
          case AlertActionNotFound(kind: AlertNotFoundKind.alertDeleted):
            anyDeleted = true;
            currentMap.remove(id);
            failed++;
        }
      } on MobileHttpException {
        failed++;
      }
    }

    final nextAlerts = currentMap.values.toList()..sort(_compareAlerts);
    String? notice;
    if (routeMissing) {
      notice = null;
    } else if (anyDeleted && failed == 1 && targetIds.length == 1) {
      notice = 'That alert was already removed on the server.';
    } else if (anyDeleted) {
      notice = acknowledged > 0
          ? '$acknowledged of ${targetIds.length} acknowledged. Some alerts were already removed.'
          : 'Those alerts were already removed on the server.';
    } else if (failed > 0) {
      notice =
          '$acknowledged of ${targetIds.length} acknowledged. $failed could not be updated.';
    }

    state = state.copyWith(
      alerts: nextAlerts,
      routeMissingBannerVisible: routeMissing,
      notice: notice,
      clearNotice: notice == null,
      serverName: installation?.displayName ?? state.serverName,
    );

    if (anyDeleted) {
      await refresh();
    }
  }

  Future<AlertActionResult?> performAction({
    required String alertId,
    required AlertActionType action,
    Duration? snoozeDuration,
    String? note,
  }) async {
    if (ref.read(appLockStateProvider).isLocked) return null;
    final installation = ref.read(activeInstallationProvider);
    final store = ref.read(installationStoreProvider);
    final api = ref.read(serviceRadarApiProvider);
    final baseUri = installation == null
        ? null
        : ServiceRadarApi.normalizeServerAddress(installation.serverAddress);
    final tokens = installation == null
        ? null
        : await store.loadTokens(installation.id);
    if (baseUri == null || tokens == null) return null;

    try {
      final result = await api.alertAction(
        baseUri: baseUri,
        accessToken: tokens.accessToken,
        alertId: alertId,
        action: action,
        snoozeDuration: snoozeDuration,
        note: note,
      );
      switch (result) {
        case AlertActionApplied(:final alert):
          final updated = [
            for (final existing in state.alerts)
              if (existing.id == alert.id) alert else existing,
          ]..sort(_compareAlerts);
          state = state.copyWith(alerts: updated, clearNotice: true);
        case AlertActionNotFound(kind: AlertNotFoundKind.routeMissing):
          state = state.copyWith(
            routeMissingBannerVisible: true,
            serverName: installation?.displayName ?? state.serverName,
          );
        case AlertActionNotFound(kind: AlertNotFoundKind.alertDeleted):
          state = state.copyWith(
            alerts: [
              for (final existing in state.alerts)
                if (existing.id != alertId) existing,
            ],
            notice: 'That alert was already removed on the server.',
          );
          await refresh();
      }
      return result;
    } on MobileHttpException catch (err) {
      state = state.copyWith(notice: err.userMessage);
      return null;
    }
  }
}

final alertsControllerProvider =
    NotifierProvider<AlertsController, AlertsState>(AlertsController.new);

/// Total open alerts (**including acknowledged**).
final openAlertCountProvider = Provider<int>((ref) {
  return ref.watch(alertsControllerProvider).openAlertCount;
});

/// Open unacknowledged (and unsnoozed) alert count for the Alerts tab badge.
final unackAlertCountProvider = Provider<int>((ref) {
  final now = ref.watch(clockProvider).now();
  return ref.watch(alertsControllerProvider).unacknowledgedCountAt(now);
});

/// Critical/emergency unacknowledged (and unsnoozed) alerts for [UnackAlertBar].
final criticalUnackAlertsProvider = Provider<List<AlertRecord>>((ref) {
  final now = ref.watch(clockProvider).now();
  return ref.watch(alertsControllerProvider).criticalUnacknowledgedAt(now);
});

// ---- Home data state & controller ----

class HomeDataState {
  const HomeDataState({
    this.counts = const HomeCounts(),
    this.recentEvents = const [],
    this.laneSeries = const [],
    this.failureSteps = const [],
    this.lastUpdatedAt,
    this.isLoading = false,
    this.isOffline = false,
    this.error,
  });

  final HomeCounts counts;
  final List<HomeEventItem> recentEvents;
  final List<OneDayLaneData> laneSeries;
  final List<FailureStep> failureSteps;
  final DateTime? lastUpdatedAt;
  final bool isLoading;
  final bool isOffline;
  final String? error;

  HomeVerdict verdictFor({
    required List<AlertRecord> alerts,
    required DateTime now,
    bool canViewDevices = true,
    bool canViewAlerts = true,
  }) {
    return computeHomeState(
      alerts: alerts,
      counts: counts,
      now: now,
      lastUpdatedAt: lastUpdatedAt,
      isOffline: isOffline,
      canViewDevices: canViewDevices,
      canViewAlerts: canViewAlerts,
    );
  }

  HomeDataState copyWith({
    HomeCounts? counts,
    List<HomeEventItem>? recentEvents,
    List<OneDayLaneData>? laneSeries,
    List<FailureStep>? failureSteps,
    DateTime? lastUpdatedAt,
    bool? isLoading,
    bool? isOffline,
    String? error,
    bool clearError = false,
  }) {
    return HomeDataState(
      counts: counts ?? this.counts,
      recentEvents: recentEvents ?? this.recentEvents,
      laneSeries: laneSeries ?? this.laneSeries,
      failureSteps: failureSteps ?? this.failureSteps,
      lastUpdatedAt: lastUpdatedAt ?? this.lastUpdatedAt,
      isLoading: isLoading ?? this.isLoading,
      isOffline: isOffline ?? this.isOffline,
      error: clearError ? null : (error ?? this.error),
    );
  }
}

class HomeDataController extends Notifier<HomeDataState> {
  @override
  HomeDataState build() => const HomeDataState();

  Future<void> refresh() async {
    if (ref.read(appLockStateProvider).isLocked) return;
    final installation = ref.read(activeInstallationProvider);
    if (installation == null) return;

    final store = ref.read(installationStoreProvider);
    final api = ref.read(serviceRadarApiProvider);
    final clock = ref.read(clockProvider);
    final baseUri = ServiceRadarApi.normalizeServerAddress(
      installation.serverAddress,
    );
    final tokens = await store.loadTokens(installation.id);
    if (baseUri == null || tokens == null) return;

    state = state.copyWith(isLoading: true, clearError: true);

    try {
      final results = await Future.wait([
        api.runSrqlQuery(
          baseUri: baseUri,
          accessToken: tokens.accessToken,
          query: SrqlQueryBuilder.devicesByAvailability(),
        ),
        api.runSrqlQuery(
          baseUri: baseUri,
          accessToken: tokens.accessToken,
          query: SrqlQueryBuilder.devicesByRisk(),
        ),
        api.runSrqlQuery(
          baseUri: baseUri,
          accessToken: tokens.accessToken,
          query: SrqlQueryBuilder.largeInstallEvents(
            time: 'last_12h',
            limit: 20,
          ),
        ),
      ]);

      final availRows = results[0].results;
      var online = 0;
      var offline = 0;
      for (final row in availRows) {
        final key = (asString(row['availability']) ?? '').toLowerCase();
        final count = asInt(row['devices']) ?? 0;
        if (key == 'available' || key == 'online') {
          online += count;
        } else if (key == 'unavailable' || key == 'offline') {
          offline += count;
        }
      }

      var riskHigh = 0;
      for (final row in results[1].results) {
        final level = (asString(row['risk_level']) ?? '').toLowerCase();
        if (level == 'critical' || level == 'high') {
          riskHigh += asInt(row['devices']) ?? 0;
        }
      }

      final events = <HomeEventItem>[];
      for (final row in results[2].results) {
        events.add(
          HomeEventItem(
            id: asStringOrEmpty(row['id']),
            title:
                asString(row['message']) ??
                asString(row['title']) ??
                'System event',
            timestamp: asDateTime(row['time']) ?? clock.now(),
            source: asString(row['host']) ?? asString(row['source']),
            severity: AlertSeverity.fromWire(asString(row['severity'])),
            deviceUid: asString(row['device_uid']),
          ),
        );
      }

      final now = clock.now();
      state = state.copyWith(
        counts: HomeCounts(
          devicesTotal: online + offline,
          devicesOnline: online,
          devicesOffline: offline,
          riskHighCount: riskHigh,
          eventsLast12h: events.length,
        ),
        recentEvents: events,
        lastUpdatedAt: now,
        isLoading: false,
        isOffline: false,
        clearError: true,
      );
    } on MobileHttpException catch (err) {
      state = state.copyWith(
        isLoading: false,
        isOffline:
            err.kind == MobileHttpErrorKind.offline ||
            err.kind == MobileHttpErrorKind.timeout,
        error: err.userMessage,
      );
    }
  }
}

final homeDataControllerProvider =
    NotifierProvider<HomeDataController, HomeDataState>(HomeDataController.new);
