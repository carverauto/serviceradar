import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_web_auth_2/flutter_web_auth_2.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/features/cameras/camera_live_controller.dart';
import 'package:serviceradar_mobile/features/cameras/camera_pip_controller.dart';
import 'package:serviceradar_mobile/features/devices/device_models.dart'
    show effectiveDevicePresence;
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
      // Keep the system browser session non-ephemeral (RFC 8252) so iOS/Android
      // password managers, iCloud Passwords Face ID AutoFill, Passkeys, and 2FA
      // verification codes work seamlessly on the server's sign-in page.
      final resultUrl = await FlutterWebAuth2.authenticate(
        url: authorizationUri.toString(),
        callbackUrlScheme: callbackUrlScheme,
        options: const FlutterWebAuth2Options(preferEphemeral: false),
      );
      final parsed = Uri.tryParse(resultUrl);
      if (parsed == null || !isMobileOAuthCallback(parsed)) {
        return const BrowserAuthRefused();
      }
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

/// Whether [uri] is the registered mobile OAuth redirect target.
bool isMobileOAuthCallback(Uri uri) {
  final expected = Uri.parse(mobileOAuthRedirectUri);
  return uri.scheme == expected.scheme &&
      uri.host.isEmpty &&
      uri.userInfo.isEmpty &&
      !uri.hasPort &&
      uri.path == expected.path &&
      !uri.hasFragment;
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

final cameraLiveSessionRegistryProvider = Provider<CameraLiveSessionRegistry>(
  (ref) => CameraLiveSessionRegistry(),
);

final cameraPipBridgeProvider = Provider<CameraPipBridge>((ref) {
  final bridge = MethodChannelCameraPipBridge();
  ref.onDispose(bridge.dispose);
  return bridge;
});

final cameraPipControllerProvider = Provider<CameraPipController>((ref) {
  final controller = CameraPipController(
    bridge: ref.watch(cameraPipBridgeProvider),
  );
  ref.onDispose(controller.dispose);
  return controller;
});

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

const Duration _tokenRefreshLeadTime = Duration(seconds: 60);

class _OAuthEndpointsCache {
  final Map<String, OAuthEndpoints> _resolved = {};
  final Map<String, Future<OAuthEndpoints?>> _inFlight = {};

  Future<OAuthEndpoints?> get(ServiceRadarApi api, Uri baseUri) {
    final key = baseUri.toString();
    final cached = _resolved[key];
    if (cached != null) return Future.value(cached);
    final pending = _inFlight[key];
    if (pending != null) return pending;

    final future = () async {
      try {
        final result = await api.discover(baseUri);
        if (result is DiscoveryParseSuccess) {
          _resolved[key] = result.info.oauth;
          return result.info.oauth;
        }
        return null;
      } on MobileHttpException {
        return null;
      } finally {
        _inFlight.remove(key);
      }
    }();
    _inFlight[key] = future;
    return future;
  }
}

final _oauthEndpointsCacheProvider = Provider<_OAuthEndpointsCache>(
  (ref) => _OAuthEndpointsCache(),
);

bool _tokenNeedsRefresh(StoredTokens tokens, DateTime now) {
  final expiresAt = tokens.expiresAt;
  final refreshToken = tokens.refreshToken;
  if (expiresAt == null || refreshToken == null || refreshToken.isEmpty) {
    return false;
  }
  return !expiresAt.isAfter(now.add(_tokenRefreshLeadTime));
}

/// Resolves and refreshes OAuth access tokens via [OAuthSessionManager].
class AuthTokenResolver {
  AuthTokenResolver(this._ref);

  final Ref _ref;

  /// Returns a valid bearer token for [installation], proactively refreshing
  /// when expiring soon (or forcing a refresh after a 401).
  Future<String?> resolve({
    required InstallationRecord installation,
    required Uri baseUri,
    bool forceRefresh = false,
    String? rejectedToken,
  }) async {
    final store = _ref.read(installationStoreProvider);
    final tokens = await store.loadTokens(installation.id);
    if (tokens == null || tokens.accessToken.isEmpty) return null;
    if (forceRefresh &&
        rejectedToken != null &&
        tokens.accessToken != rejectedToken) {
      return tokens.accessToken;
    }

    final now = _ref.read(clockProvider).now();
    if (!forceRefresh && !_tokenNeedsRefresh(tokens, now)) {
      return tokens.accessToken;
    }

    final refreshToken = tokens.refreshToken;
    if (refreshToken == null || refreshToken.isEmpty) {
      return forceRefresh ? null : tokens.accessToken;
    }

    final endpoints = await _ref
        .read(_oauthEndpointsCacheProvider)
        .get(_ref.read(serviceRadarApiProvider), baseUri);
    if (endpoints == null) {
      return forceRefresh ? null : tokens.accessToken;
    }

    final outcome = await _ref
        .read(oauthSessionManagerProvider)
        .refresh(
          installation: installation,
          baseUri: baseUri,
          endpoints: endpoints,
          respectRetryWindow: !forceRefresh,
        );

    switch (outcome.status) {
      case RefreshStatus.refreshed:
        return outcome.accessToken;
      case RefreshStatus.unanswered:
        return forceRefresh ? null : tokens.accessToken;
      case RefreshStatus.interrupted:
        return (await store.loadTokens(installation.id))?.accessToken;
      case RefreshStatus.sessionEnded:
        if (_ref.mounted) {
          _ref.read(sessionEndedNoticeProvider).mark();
          unawaited(_ref.read(installationsProvider.notifier).reload());
        }
        return null;
      case RefreshStatus.noToken:
        return null;
    }
  }

  /// Runs [action] with [initialToken]; after an HTTP 401 it refreshes once,
  /// passing the rejected token so concurrent 401s share one refresh.
  Future<T> runWithRetry<T>({
    required InstallationRecord installation,
    required Uri baseUri,
    required String initialToken,
    required Future<T> Function(String accessToken) action,
  }) async {
    try {
      return await action(initialToken);
    } on MobileHttpException catch (err) {
      if (err.statusCode != 401) rethrow;
      final refreshed = await resolve(
        installation: installation,
        baseUri: baseUri,
        forceRefresh: true,
        rejectedToken: initialToken,
      );
      if (refreshed == null || refreshed == initialToken) rethrow;
      return action(refreshed);
    }
  }

  /// Signs out of [installation], revoking its token on the server when the
  /// OAuth endpoints can be discovered, and always wiping local session data.
  Future<void> signOut(InstallationRecord installation) async {
    final wasActive =
        _ref.read(activeInstallationProvider)?.id == installation.id;
    final baseUri = ServiceRadarApi.normalizeServerAddress(
      installation.serverAddress,
    );
    OAuthEndpoints? endpoints;
    if (baseUri != null) {
      try {
        endpoints = await _ref
            .read(_oauthEndpointsCacheProvider)
            .get(_ref.read(serviceRadarApiProvider), baseUri);
      } on Object {
        endpoints = null;
      }
    }
    await _ref
        .read(oauthSessionManagerProvider)
        .signOut(
          installation: installation,
          baseUri: baseUri,
          endpoints: endpoints,
        );
    if (!_ref.mounted || !wasActive) return;
    _ref.read(sessionEndedNoticeProvider).take();
    _ref.read(signOutGenerationProvider.notifier).bump();
    _ref
      ..invalidate(bootstrapProvider)
      ..invalidate(alertsControllerProvider)
      ..invalidate(homeDataControllerProvider);
  }
}

/// Bumped after every sign-out so session-scoped providers rebuild empty.
class SignOutGeneration extends Notifier<int> {
  @override
  int build() => 0;

  void bump() => state++;
}

final signOutGenerationProvider = NotifierProvider<SignOutGeneration, int>(
  SignOutGeneration.new,
);

/// One-shot flag set when the server ends a session, so the next redirect to
/// sign-in can explain why.
class SessionEndedNotice {
  bool _pending = false;

  void mark() => _pending = true;

  bool take() {
    final pending = _pending;
    _pending = false;
    return pending;
  }
}

final sessionEndedNoticeProvider = Provider<SessionEndedNotice>(
  (ref) => SessionEndedNotice(),
);

final authTokenResolverProvider = Provider<AuthTokenResolver>(
  AuthTokenResolver.new,
);

/// Returns a valid bearer token for [installation], proactively refreshing via
/// [OAuthSessionManager] when expiring soon (or forcing a refresh after a 401).
Future<String?> resolveValidAccessToken(
  Ref ref, {
  required InstallationRecord installation,
  required Uri baseUri,
  bool forceRefresh = false,
  String? rejectedToken,
}) => ref
    .read(authTokenResolverProvider)
    .resolve(
      installation: installation,
      baseUri: baseUri,
      forceRefresh: forceRefresh,
      rejectedToken: rejectedToken,
    );

Future<T> _runWithAuthRetry<T>(
  Ref ref, {
  required InstallationRecord installation,
  required Uri baseUri,
  required String initialToken,
  required Future<T> Function(String accessToken) action,
}) => ref
    .read(authTokenResolverProvider)
    .runWithRetry(
      installation: installation,
      baseUri: baseUri,
      initialToken: initialToken,
      action: action,
    );

/// [ApiAuth] for one installation: resolves the stored token on every call and
/// retries once with a refreshed token after an HTTP 401.
class InstallationApiAuth implements ApiAuth {
  InstallationApiAuth(
    this._resolver, {
    required this.installation,
    required this.baseUri,
  });

  final AuthTokenResolver _resolver;
  final InstallationRecord installation;
  final Uri baseUri;

  @override
  Future<T> run<T>(Future<T> Function(String accessToken) action) => _resolver
      ._ref
      .read(appLockControllerProvider)
      .runWhenUnlocked(() => _runUnlocked(action));

  Future<T> _runUnlocked<T>(
    Future<T> Function(String accessToken) action,
  ) async {
    final token = await _resolver.resolve(
      installation: installation,
      baseUri: baseUri,
    );
    if (token == null || token.isEmpty) {
      throw const MobileHttpException(
        kind: MobileHttpErrorKind.httpStatus,
        statusCode: 401,
        message: 'Your session has ended. Sign in again.',
      );
    }
    return _resolver.runWithRetry(
      installation: installation,
      baseUri: baseUri,
      initialToken: token,
      action: action,
    );
  }
}

class _SafeSrqlResult {
  const _SafeSrqlResult({this.result, this.error});

  final SrqlResult? result;
  final MobileHttpException? error;

  bool get ok => result != null;
}

Future<_SafeSrqlResult> _runSafeSrql(
  Ref ref, {
  required ApiAuth auth,
  required Uri baseUri,
  required String query,
}) async {
  final api = ref.read(serviceRadarApiProvider);
  try {
    final result = await auth.run(
      (token) =>
          api.runSrqlQuery(baseUri: baseUri, accessToken: token, query: query),
    );
    return _SafeSrqlResult(result: result);
  } on MobileHttpException catch (err) {
    return _SafeSrqlResult(error: err);
  }
}

// ---- App lock reactive state ----

class AppLockSnapshot {
  const AppLockSnapshot({
    this.isLocked = false,
    this.isHydrating = false,
    this.timeoutSeconds,
  });

  factory AppLockSnapshot.of(AppLockController controller) => AppLockSnapshot(
    isLocked: controller.isLocked,
    isHydrating: controller.isHydrating,
    timeoutSeconds: controller.lockAfterSeconds,
  );

  final bool isLocked;
  final bool isHydrating;
  final int? timeoutSeconds;

  bool get isEnabled => timeoutSeconds != null;
}

class AppLockStateNotifier extends Notifier<AppLockSnapshot> {
  @override
  AppLockSnapshot build() {
    return AppLockSnapshot.of(ref.watch(appLockControllerProvider));
  }

  /// Loads the persisted lock timeout after a cold start. The controller must
  /// already be in [AppLockController.beginHydration] so the app stays locked
  /// (and sends no requests) until this completes; an unreadable setting fails
  /// closed by keeping the app locked.
  Future<void> loadPersistedTimeout() async {
    final store = ref.read(installationStoreProvider);
    final controller = ref.read(appLockControllerProvider);
    int? timeout;
    try {
      timeout = await store.loadLockTimeoutSeconds();
    } on Object {
      timeout = 0;
    }
    if (!ref.mounted) return;
    controller.completeHydration(timeout);
    state = AppLockSnapshot.of(controller);
  }

  Future<void> setTimeoutSeconds(int? seconds) async {
    final controller = ref.read(appLockControllerProvider);
    final store = ref.read(installationStoreProvider);
    controller.setLockAfterSeconds(seconds);
    await store.saveLockTimeoutSeconds(seconds);
    if (!ref.mounted) return;
    state = AppLockSnapshot.of(controller);
  }

  void lock() {
    final controller = ref.read(appLockControllerProvider);
    controller.lock();
    state = AppLockSnapshot.of(controller);
  }

  void onBackground([DateTime? at]) {
    ref.read(appLockControllerProvider).onBackground(at);
  }

  void setPipActive(
    bool active, {
    bool isAppInBackground = false,
    DateTime? at,
  }) {
    final controller = ref.read(appLockControllerProvider);
    controller.setPipActive(
      active,
      isAppInBackground: isAppInBackground,
      at: at,
    );
    final next = AppLockSnapshot.of(controller);
    if (next.isLocked != state.isLocked ||
        next.isHydrating != state.isHydrating ||
        next.timeoutSeconds != state.timeoutSeconds) {
      state = next;
    }
  }

  bool onForeground([DateTime? at, Duration? explicitElapsed]) {
    final controller = ref.read(appLockControllerProvider);
    final locked = controller.onForeground(at, explicitElapsed);
    state = AppLockSnapshot.of(controller);
    return locked;
  }

  void onRestart() {
    final controller = ref.read(appLockControllerProvider);
    controller.onRestart();
    state = AppLockSnapshot.of(controller);
  }

  Future<bool> unlock({String reason = 'Unlock ServiceRadar'}) async {
    final controller = ref.read(appLockControllerProvider);
    final ok = await controller.unlock(reason: reason);
    if (!ref.mounted) return ok;
    state = AppLockSnapshot.of(controller);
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
    if (!ref.mounted) return;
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

  Future<void> recordLastUser(
    String installationId, {
    String? userId,
    String? email,
  }) async {
    final store = ref.read(installationStoreProvider);
    final changed = await store.recordLastUser(
      installationId,
      userId: userId,
      email: email,
    );
    if (changed) {
      await reload();
    }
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

    final identity = ref.watch(
      activeInstallationProvider.select(
        (rec) => rec == null ? null : (rec.id, rec.serverAddress),
      ),
    );
    if (identity == null) return null;
    final installation = ref.read(activeInstallationProvider);
    if (installation == null) return null;

    final baseUri = ServiceRadarApi.normalizeServerAddress(
      installation.serverAddress,
    );
    if (baseUri == null) return null;

    final accessToken = await resolveValidAccessToken(
      ref,
      installation: installation,
      baseUri: baseUri,
    );
    if (accessToken == null) return null;

    final api = ref.watch(serviceRadarApiProvider);
    try {
      final info = await _runWithAuthRetry(
        ref,
        installation: installation,
        baseUri: baseUri,
        initialToken: accessToken,
        action: (token) =>
            api.getBootstrap(baseUri: baseUri, accessToken: token),
      );
      if (ref.mounted) {
        final userId = info.user.id.trim();
        final email = info.user.email.trim();
        if (userId.isNotEmpty || email.isNotEmpty) {
          unawaited(
            ref
                .read(installationsProvider.notifier)
                .recordLastUser(
                  installation.id,
                  userId: userId.isEmpty ? null : userId,
                  email: email.isEmpty ? null : email,
                ),
          );
        }
      }
      return info;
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

const overviewHomeDashboard = HomeDashboardChoice(
  id: 'overview',
  type: 'overview',
  title: 'Overview',
);

final homeDashboardChoiceProvider = Provider<HomeDashboardChoice?>((ref) {
  final active = ref.watch(activeInstallationProvider);
  final local = active?.homeDashboard;
  if (local != null) {
    return local.type == overviewHomeDashboard.type ? null : local;
  }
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

/// Result of sending one alert action to several alerts.
class AlertBatchOutcome {
  const AlertBatchOutcome({
    required this.action,
    required this.requested,
    required this.applied,
    required this.notApplied,
    required this.removed,
    required this.routeMissing,
    required this.serverName,
  });

  final AlertActionType action;
  final int requested;
  final Map<String, AlertRecord> applied;
  final Set<String> notApplied;
  final Set<String> removed;
  final bool routeMissing;
  final String serverName;

  String? get notice {
    if (routeMissing) return null;
    final verb = switch (action) {
      AlertActionType.acknowledge => 'acknowledged',
      AlertActionType.snooze => 'snoozed',
      AlertActionType.unsnooze => 'unsnoozed',
      AlertActionType.resolve => 'resolved',
    };
    final done = applied.length;
    final failed = notApplied.length + removed.length;
    if (removed.isNotEmpty && failed == 1 && requested == 1) {
      return 'That alert was already removed on the server.';
    }
    if (removed.isNotEmpty) {
      return done > 0
          ? '$done of $requested $verb. Some alerts were already removed.'
          : 'Those alerts were already removed on the server.';
    }
    if (failed > 0) {
      return '$done of $requested $verb. $failed could not be updated.';
    }
    return null;
  }
}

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

const Duration batchAckUndoWindow = Duration(seconds: 5);

class AlertsController extends Notifier<AlertsState> {
  String? _lastLoadedInstallationId;
  Future<void>? _inFlightRefresh;
  String? _inFlightInstallationId;
  Timer? _batchAckTimer;

  @override
  AlertsState build() {
    _batchAckTimer?.cancel();
    _batchAckTimer = null;
    ref.onDispose(() {
      _batchAckTimer?.cancel();
      _batchAckTimer = null;
    });
    final installationId = ref.watch(
      activeInstallationProvider.select((rec) => rec?.id),
    );
    ref.listen(appLockStateProvider.select((s) => s.isLocked), (prev, next) {
      if (prev == true && next == false) {
        unawaited(_commitThenRefresh());
      }
    });
    if (installationId == null) {
      _lastLoadedInstallationId = null;
    } else if (!ref.read(appLockStateProvider).isLocked &&
        _lastLoadedInstallationId != installationId) {
      _lastLoadedInstallationId = installationId;
      Future.microtask(refresh);
    }
    return const AlertsState();
  }

  Future<void> _commitThenRefresh() async {
    if (state.pendingBatchAck != null) await commitBatchAck();
    if (ref.mounted) await refresh();
  }

  Future<({InstallationRecord installation, Uri baseUri, ApiAuth auth})?>
  _activeAuth() async {
    if (ref.read(appLockStateProvider).isLocked) return null;
    var installation = ref.read(activeInstallationProvider);
    if (installation == null) {
      try {
        installation = (await ref.read(installationsProvider.future)).active;
      } on Object {
        return null;
      }
      if (!ref.mounted) return null;
    }
    if (installation == null) return null;
    final baseUri = ServiceRadarApi.normalizeServerAddress(
      installation.serverAddress,
    );
    if (baseUri == null) return null;
    return (
      installation: installation,
      baseUri: baseUri,
      auth: InstallationApiAuth(
        ref.read(authTokenResolverProvider),
        installation: installation,
        baseUri: baseUri,
      ),
    );
  }

  void setFilter(AlertFilter filter) {
    state = state.copyWith(filter: filter);
  }

  void cancelBatchAckTimer() {
    _batchAckTimer?.cancel();
    _batchAckTimer = null;
  }

  void dismissNotice() {
    state = state.copyWith(clearNotice: true);
  }

  void dismissRouteMissingBanner() {
    state = state.copyWith(routeMissingBannerVisible: false);
  }

  final Set<String> _presenceLookups = {};

  Future<void> resolveDevicePresence(String deviceUid) async {
    if (deviceUid.isEmpty ||
        state.devicePresenceFor(deviceUid) != DevicePresence.unknown ||
        !_presenceLookups.add(deviceUid)) {
      return;
    }
    try {
      final session = await _activeAuth();
      if (session == null || !ref.mounted) return;
      final (:installation, :baseUri, :auth) = session;
      final api = ref.read(serviceRadarApiProvider);
      final result = await auth.run(
        (token) => api.runSrqlQuery(
          baseUri: baseUri,
          accessToken: token,
          query: SrqlQueryBuilder.deviceDetail(deviceUid),
        ),
      );
      if (!ref.mounted ||
          ref.read(activeInstallationProvider)?.id != installation.id ||
          result.results.isEmpty) {
        return;
      }
      final presence = effectiveDevicePresence(
        DeviceRecord.fromJson(result.results.first),
        ref.read(clockProvider).now(),
      );
      if (presence == DevicePresence.unknown) return;
      state = state.copyWith(
        devicePresenceByUid: {
          ...state.devicePresenceByUid,
          deviceUid: presence,
        },
      );
    } on Object {
      return;
    } finally {
      _presenceLookups.remove(deviceUid);
    }
  }

  Future<void> refresh() {
    if (ref.read(appLockStateProvider).isLocked) return Future.value();
    final installation = ref.read(activeInstallationProvider);
    if (installation == null) return Future.value();

    final existing = _inFlightRefresh;
    if (existing != null && _inFlightInstallationId == installation.id) {
      return existing;
    }

    final future = _doRefresh(installation);
    _inFlightRefresh = future;
    _inFlightInstallationId = installation.id;
    future.whenComplete(() {
      if (identical(_inFlightRefresh, future)) {
        _inFlightRefresh = null;
        _inFlightInstallationId = null;
      }
    });
    return future;
  }

  Future<void> _doRefresh(InstallationRecord installation) async {
    final installationId = installation.id;
    final api = ref.read(serviceRadarApiProvider);
    final clock = ref.read(clockProvider);
    final baseUri = ServiceRadarApi.normalizeServerAddress(
      installation.serverAddress,
    );
    if (baseUri == null) return;

    final accessToken = await resolveValidAccessToken(
      ref,
      installation: installation,
      baseUri: baseUri,
    );
    if (!ref.mounted ||
        ref.read(activeInstallationProvider)?.id != installationId) {
      return;
    }
    if (accessToken == null) {
      // Allow auto-load to re-fire once sign-in stores tokens.
      if (_lastLoadedInstallationId == installationId) {
        _lastLoadedInstallationId = null;
      }
      return;
    }

    state = state.copyWith(
      isRefreshing: true,
      isLoading: state.alerts.isEmpty,
      clearError: true,
      serverName: installation.displayName,
    );

    final auth = InstallationApiAuth(
      ref.read(authTokenResolverProvider),
      installation: installation,
      baseUri: baseUri,
    );
    try {
      SrqlResult result;
      try {
        result = await auth.run(
          (token) => api.runSrqlQuery(
            baseUri: baseUri,
            accessToken: token,
            query: SrqlQueryBuilder.openAlerts(limit: 100),
          ),
        );
      } on MobileHttpException catch (err) {
        if (err.statusCode != 400) rethrow;
        if (!ref.mounted) return;
        result = await auth.run(
          (token) => api.runSrqlQuery(
            baseUri: baseUri,
            accessToken: token,
            query:
                'in:alerts $openAlertStatuses sort:triggered_at:desc limit:100',
          ),
        );
      }
      if (!ref.mounted ||
          ref.read(activeInstallationProvider)?.id != installationId) {
        return;
      }

      final pendingIds =
          state.pendingBatchAck?.alertIds.toSet() ?? const <String>{};
      final ackedAt = clock.now();
      final parsed = [
        for (final row in result.results)
          _withPendingAck(AlertRecord.fromJson(row), pendingIds, ackedAt),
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
      if (!ref.mounted ||
          ref.read(activeInstallationProvider)?.id != installationId) {
        return;
      }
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

  /// Optimistically marks [alertIds] acknowledged and commits them to the
  /// server after [batchAckUndoWindow] unless [undoBatchAck] runs first.
  ///
  /// A batch that is still pending when a new one is staged is committed
  /// immediately, so no acknowledgement is ever dropped.
  void stageBatchAck(List<String> alertIds) {
    if (alertIds.isEmpty) return;
    if (state.pendingBatchAck != null) {
      unawaited(commitBatchAck());
    }
    final now = ref.read(clockProvider).now();
    final idSet = alertIds.toSet();
    final previous = [
      for (final alert in state.alerts)
        if (idSet.contains(alert.id)) alert,
    ];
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
    _batchAckTimer?.cancel();
    final timer = Timer(batchAckUndoWindow, () {
      _batchAckTimer = null;
      unawaited(commitBatchAck());
    });
    _batchAckTimer = timer;
  }

  /// Reverts the staged batch acknowledge before it is sent to the server.
  void undoBatchAck() {
    final pending = state.pendingBatchAck;
    if (pending == null) return;
    _batchAckTimer?.cancel();
    _batchAckTimer = null;
    state = state.copyWith(
      alerts: _revert(state.alerts, pending.previousAlerts, pending.alertIds),
      clearPendingBatchAck: true,
    );
  }

  static AlertRecord _withPendingAck(
    AlertRecord alert,
    Set<String> pendingIds,
    DateTime ackedAt,
  ) {
    if (!pendingIds.contains(alert.id) || !alert.status.isUnacknowledgedOpen) {
      return alert;
    }
    return _withStatus(
      alert,
      status: AlertStatus.acknowledged,
      acknowledgedAt: ackedAt,
    );
  }

  static List<AlertRecord> _revert(
    List<AlertRecord> current,
    List<AlertRecord> previous,
    Iterable<String> ids,
  ) {
    final idSet = ids.toSet();
    final previousById = {for (final a in previous) a.id: a};
    return [
      for (final alert in current)
        if (idSet.contains(alert.id) && previousById.containsKey(alert.id))
          previousById[alert.id]!
        else
          alert,
    ]..sort(_compareAlerts);
  }

  /// Commits a staged (or explicit) batch acknowledge against the server.
  ///
  /// - Shows [ShiftAlert404Banner] at most ONCE per batch if the server lacks
  ///   the mobile alert action route, keeping alerts unacknowledged.
  /// - Reloads and shows a plain notice if any alert was genuinely deleted.
  /// - Shows a partial summary when only some alerts succeed.
  Future<void> commitBatchAck([List<String>? explicitIds]) async {
    final pending = explicitIds == null ? state.pendingBatchAck : null;
    final targetIds = explicitIds ?? pending?.alertIds ?? const [];
    final previousAlerts = pending?.previousAlerts ?? state.alerts;

    if (pending != null) {
      _batchAckTimer?.cancel();
      _batchAckTimer = null;
      if (ref.read(appLockStateProvider).isLocked) return;
      state = state.copyWith(clearPendingBatchAck: true);
    }
    if (targetIds.isEmpty) return;

    final installationId = ref.read(activeInstallationProvider)?.id;
    final outcome = await _sendBatch(
      alertIds: targetIds,
      action: AlertActionType.acknowledge,
    );
    if (!_isActive(installationId)) return;
    if (outcome == null) {
      state = state.copyWith(
        alerts: _revert(state.alerts, previousAlerts, targetIds),
      );
      return;
    }

    final merged = [
      for (final alert in _revert(
        state.alerts,
        previousAlerts,
        outcome.notApplied,
      ))
        if (!outcome.removed.contains(alert.id))
          outcome.applied[alert.id] ?? alert,
    ]..sort(_compareAlerts);
    final notice = outcome.notice;
    state = state.copyWith(
      alerts: merged,
      routeMissingBannerVisible: outcome.routeMissing,
      notice: notice,
      clearNotice: notice == null,
      serverName: outcome.serverName,
    );

    if (outcome.removed.isNotEmpty) {
      await refresh();
    }
  }

  /// Sends one action for each alert, stopping after the server reports the
  /// mobile alert action route is missing, and merges the result into state.
  Future<AlertBatchOutcome?> performBatchAction({
    required List<String> alertIds,
    required AlertActionType action,
    Duration? snoozeDuration,
  }) async {
    if (alertIds.isEmpty) return null;
    final installationId = ref.read(activeInstallationProvider)?.id;
    final outcome = await _sendBatch(
      alertIds: alertIds,
      action: action,
      snoozeDuration: snoozeDuration,
    );
    if (!_isActive(installationId) || outcome == null) return null;

    final notice = outcome.notice;
    state = state.copyWith(
      alerts: [
        for (final alert in state.alerts)
          if (!outcome.removed.contains(alert.id))
            outcome.applied[alert.id] ?? alert,
      ]..sort(_compareAlerts),
      routeMissingBannerVisible: outcome.routeMissing,
      notice: notice,
      clearNotice: notice == null,
      serverName: outcome.serverName,
    );
    if (outcome.removed.isNotEmpty) {
      await refresh();
    }
    return outcome;
  }

  Future<AlertBatchOutcome?> _sendBatch({
    required List<String> alertIds,
    required AlertActionType action,
    Duration? snoozeDuration,
  }) async {
    final session = await _activeAuth();
    if (session == null || !ref.mounted) return null;
    final (:installation, :baseUri, :auth) = session;
    final api = ref.read(serviceRadarApiProvider);

    var routeMissing = false;
    final applied = <String, AlertRecord>{};
    final removed = <String>{};
    final notApplied = <String>{};

    for (final id in alertIds) {
      if (routeMissing) {
        notApplied.add(id);
        continue;
      }
      try {
        final result = await auth.run(
          (token) => api.alertAction(
            baseUri: baseUri,
            accessToken: token,
            alertId: id,
            action: action,
            snoozeDuration: snoozeDuration,
          ),
        );
        if (!ref.mounted) return null;
        switch (result) {
          case AlertActionApplied(:final alert):
            applied[alert.id] = alert;
          case AlertActionNotFound(kind: AlertNotFoundKind.routeMissing):
            routeMissing = true;
            notApplied.add(id);
          case AlertActionNotFound(kind: AlertNotFoundKind.alertDeleted):
            removed.add(id);
        }
      } on MobileHttpException {
        if (!ref.mounted) return null;
        notApplied.add(id);
      }
    }

    return AlertBatchOutcome(
      action: action,
      requested: alertIds.length,
      applied: applied,
      notApplied: notApplied,
      removed: removed,
      routeMissing: routeMissing,
      serverName: installation.displayName,
    );
  }

  Future<AlertActionResult?> performAction({
    required String alertId,
    required AlertActionType action,
    Duration? snoozeDuration,
    String? note,
  }) async {
    final session = await _activeAuth();
    if (session == null || !ref.mounted) return null;
    final (:installation, :baseUri, :auth) = session;
    final api = ref.read(serviceRadarApiProvider);

    try {
      final result = await auth.run(
        (token) => api.alertAction(
          baseUri: baseUri,
          accessToken: token,
          alertId: alertId,
          action: action,
          snoozeDuration: snoozeDuration,
          note: note,
        ),
      );
      if (!_isActive(installation.id)) return null;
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
            serverName: installation.displayName,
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
      if (!_isActive(installation.id)) return null;
      state = state.copyWith(notice: err.userMessage);
      return null;
    }
  }

  bool _isActive(String? installationId) =>
      ref.mounted &&
      installationId != null &&
      ref.read(activeInstallationProvider)?.id == installationId;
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
    this.traffic,
    this.laneSeries = const [],
    this.lastUpdatedAt,
    this.isLoading = false,
    this.isOffline = false,
    this.error,
  });

  final HomeCounts counts;
  final List<HomeEventItem> recentEvents;
  final HomeTrafficSummary? traffic;
  final List<OneDayLaneData> laneSeries;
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
      error: error,
      canViewDevices: canViewDevices,
      canViewAlerts: canViewAlerts,
    );
  }

  HomeDataState copyWith({
    HomeCounts? counts,
    List<HomeEventItem>? recentEvents,
    HomeTrafficSummary? traffic,
    bool clearTraffic = false,
    List<OneDayLaneData>? laneSeries,
    DateTime? lastUpdatedAt,
    bool? isLoading,
    bool? isOffline,
    String? error,
    bool clearError = false,
  }) {
    return HomeDataState(
      counts: counts ?? this.counts,
      recentEvents: recentEvents ?? this.recentEvents,
      traffic: clearTraffic ? null : (traffic ?? this.traffic),
      laneSeries: laneSeries ?? this.laneSeries,
      lastUpdatedAt: lastUpdatedAt ?? this.lastUpdatedAt,
      isLoading: isLoading ?? this.isLoading,
      isOffline: isOffline ?? this.isOffline,
      error: clearError ? null : (error ?? this.error),
    );
  }
}

double? _parseTrafficBytes(Map<String, Object?>? row) {
  if (row == null) return null;
  final value =
      asDouble(row['value']) ??
      asDouble(row['bytes_total']) ??
      asDouble(row['total_bytes']) ??
      asDouble(row['sum']);
  if (value == null || value < 0) return null;
  return value;
}

(String, String) _formatBitRate(double bps) {
  String fmt(double v) => v.toStringAsFixed(v >= 100 ? 0 : (v >= 10 ? 1 : 2));
  if (bps >= 1e9) return (fmt(bps / 1e9), 'Gbit/s');
  if (bps >= 1e6) return (fmt(bps / 1e6), 'Mbit/s');
  if (bps >= 1e3) return (fmt(bps / 1e3), 'kbit/s');
  return (bps.toStringAsFixed(0), 'bit/s');
}

String? _formatReferenceRate(double maxBps) {
  if (maxBps <= 0) return null;
  final (scale, unit) = maxBps >= 1e9
      ? (1e9, 'Gbit/s')
      : maxBps >= 1e6
      ? (1e6, 'Mbit/s')
      : maxBps >= 1e3
      ? (1e3, 'kbit/s')
      : (1.0, 'bit/s');
  final target = (maxBps / 2) / scale;
  if (target <= 0) return null;
  final magnitude = math
      .pow(10, (math.log(target) / math.ln10).floor())
      .toDouble();
  final normalized = target / magnitude;
  final step = normalized >= 7.5
      ? 10.0
      : normalized >= 3.5
      ? 5.0
      : normalized >= 1.5
      ? 2.0
      : 1.0;
  final nice = step * magnitude;
  final labelNum = nice >= 10 || nice == nice.roundToDouble()
      ? nice.round().toString()
      : nice.toStringAsFixed(1);
  return '$labelNum $unit';
}

bool _isStarRocksRequired(BootstrapInfo? bootstrap) {
  final feature = bootstrap?.features[MobileFeatureId.flows.wireName];
  return feature != null &&
      !feature.available &&
      feature.reason == FeatureUnavailableReason.starrocksRequired;
}

bool _srqlErrorMentionsStarRocks(_SafeSrqlResult safe) {
  if (safe.result?.error?.toLowerCase().contains('starrocks_required') ==
      true) {
    return true;
  }
  final body = safe.error?.responseBody?.toLowerCase();
  return body != null && body.contains('starrocks_required');
}

OneDayLaneData _buildOutagesLane(
  List<Map<String, Object?>> rows,
  DateTime windowStart,
) {
  final counts = List<int>.filled(24, 0);
  var total = 0;

  for (final row in rows) {
    final ts = asDateTime(row['changed_at']) ?? asDateTime(row['time']);
    if (ts == null) continue;
    total++;
    final offsetSeconds = ts.toUtc().difference(windowStart).inSeconds;
    if (offsetSeconds >= 0) {
      final bucket = (offsetSeconds ~/ 3600).clamp(0, 23);
      counts[bucket]++;
    }
  }

  final segments = [
    for (final c in counts)
      if (c >= 3)
        LaneSegmentStatus.critical
      else if (c > 0)
        LaneSegmentStatus.warning
      else
        LaneSegmentStatus.ok,
  ];
  return OneDayLaneData(
    label: 'Outages',
    summary: total == 0 ? 'None' : '$total ${total == 1 ? 'drop' : 'drops'}',
    segments: segments,
  );
}

OneDayLaneData _buildAlertsLane(List<Map<String, Object?>> rows) {
  var total = 0;
  var critical = 0;
  var warning = 0;
  for (final row in rows) {
    final count = asInt(row['alerts']) ?? asInt(row['count']) ?? 0;
    total += count;
    final sev = AlertSeverity.fromWire(asString(row['severity']));
    if (sev.isHighPriority) {
      critical += count;
    } else if (sev == AlertSeverity.warning) {
      warning += count;
    }
  }
  final status = critical > 0
      ? LaneSegmentStatus.critical
      : warning > 0
      ? LaneSegmentStatus.warning
      : LaneSegmentStatus.ok;
  final summary = total == 0
      ? 'None'
      : critical > 0
      ? '$total raised · $critical critical'
      : '$total raised';
  return OneDayLaneData(label: 'Alerts', summary: summary, segments: [status]);
}

const int _homeLogErrorRowLimit = 500;

OneDayLaneData? _buildLogErrorsLane({
  required _SafeSrqlResult hourly,
  required _SafeSrqlResult? rollupFallback,
  required DateTime windowStart,
}) {
  if (hourly.ok) {
    final counts = List<int>.filled(24, 0);
    final rows = hourly.result!.results;
    final total = rows.length;
    for (final row in rows) {
      final ts = asDateTime(row['timestamp']) ?? asDateTime(row['time']);
      if (ts != null) {
        final offsetSeconds = ts.toUtc().difference(windowStart).inSeconds;
        if (offsetSeconds >= 0) {
          counts[(offsetSeconds ~/ 3600).clamp(0, 23)]++;
        }
      }
    }
    final totalLabel = total >= _homeLogErrorRowLimit ? '$total+' : '$total';
    final segments = [
      for (final c in counts)
        if (c >= 10)
          LaneSegmentStatus.critical
        else if (c > 0)
          LaneSegmentStatus.warning
        else
          LaneSegmentStatus.ok,
    ];
    return OneDayLaneData(
      label: 'Log errors',
      summary: total == 0 ? 'None' : '$totalLabel in 24h',
      segments: segments,
    );
  }
  if (rollupFallback != null && rollupFallback.ok) {
    final row = rollupFallback.result!.results.firstOrNull;
    if (row == null) return null;
    final errors = (asInt(row['fatal']) ?? 0) + (asInt(row['error']) ?? 0);
    final warnings = asInt(row['warning']) ?? 0;
    final status = errors > 0
        ? LaneSegmentStatus.critical
        : warnings > 0
        ? LaneSegmentStatus.warning
        : LaneSegmentStatus.ok;
    final summary = errors > 0
        ? '$errors errors (1h)'
        : warnings > 0
        ? '$warnings warnings (1h)'
        : 'None (1h)';
    return OneDayLaneData(
      label: 'Log errors',
      summary: summary,
      segments: [status],
    );
  }
  return null;
}

HomeTrafficSummary? _buildHomeTrafficSummary({
  required _SafeSrqlResult? daySeries,
  required _SafeSrqlResult? hourTotal,
  required _SafeSrqlResult? topSender,
  required DateTime windowStart,
  required DateTime referenceTime,
}) {
  if (daySeries == null ||
      !daySeries.ok ||
      _srqlErrorMentionsStarRocks(daySeries)) {
    return null;
  }
  final bucketBytes = List<double>.filled(24, 0);
  var parsedRows = 0;
  for (final row in daySeries.result!.results) {
    final ts =
        asDateTime(row['bucket']) ??
        asDateTime(row['timestamp']) ??
        asDateTime(row['time']);
    final bytes = _parseTrafficBytes(row);
    if (ts == null || bytes == null) continue;
    final offsetSeconds = ts.toUtc().difference(windowStart).inSeconds;
    if (offsetSeconds >= 0) {
      bucketBytes[(offsetSeconds ~/ 3600).clamp(0, 23)] += bytes;
      parsedRows++;
    }
  }
  if (parsedRows == 0) return null;

  final points = [for (final b in bucketBytes) (b * 8.0) / 3600.0];
  final hourTotalBytes =
      hourTotal != null &&
          hourTotal.ok &&
          !_srqlErrorMentionsStarRocks(hourTotal)
      ? _parseTrafficBytes(hourTotal.result!.results.firstOrNull)
      : null;
  final currentBps = hourTotalBytes != null
      ? (hourTotalBytes * 8.0) / 3600.0
      : points.last;
  final (value, unit) = _formatBitRate(currentBps);
  final maxBps = points.reduce(math.max);

  String? topSenderLabel;
  if (topSender != null &&
      topSender.ok &&
      !_srqlErrorMentionsStarRocks(topSender)) {
    final row = topSender.result!.results.firstOrNull;
    final ip = row == null ? null : asString(row['src_endpoint_ip'])?.trim();
    if (ip != null && ip.isNotEmpty) {
      final senderBytes = _parseTrafficBytes(row);
      if (senderBytes != null &&
          senderBytes > 0 &&
          hourTotalBytes != null &&
          hourTotalBytes > 0 &&
          senderBytes <= hourTotalBytes * 1.01) {
        final pct = ((senderBytes / hourTotalBytes) * 100).round().clamp(
          1,
          100,
        );
        topSenderLabel = '$ip, $pct%';
      } else {
        topSenderLabel = ip;
      }
    }
  }

  return HomeTrafficSummary(
    headline: 'Reported traffic at ${formatShortTime(referenceTime)}',
    value: value,
    unit: unit,
    points: points,
    topSenderLabel: topSenderLabel,
    referenceLabel: _formatReferenceRate(maxBps),
  );
}

class HomeDataController extends Notifier<HomeDataState> {
  String? _lastLoadedInstallationId;
  Future<void>? _inFlightRefresh;
  String? _inFlightInstallationId;

  @override
  HomeDataState build() {
    final installationId = ref.watch(
      activeInstallationProvider.select((rec) => rec?.id),
    );
    ref.listen(appLockStateProvider.select((s) => s.isLocked), (prev, next) {
      if (prev == true && next == false) {
        unawaited(refresh());
      }
    });
    if (installationId == null) {
      _lastLoadedInstallationId = null;
    } else if (!ref.read(appLockStateProvider).isLocked &&
        _lastLoadedInstallationId != installationId) {
      _lastLoadedInstallationId = installationId;
      Future.microtask(refresh);
    }
    return const HomeDataState();
  }

  Future<void> refresh() {
    if (ref.read(appLockStateProvider).isLocked) return Future.value();
    final installation = ref.read(activeInstallationProvider);
    if (installation == null) return Future.value();

    final existing = _inFlightRefresh;
    if (existing != null && _inFlightInstallationId == installation.id) {
      return existing;
    }

    final future = _doRefresh(installation);
    _inFlightRefresh = future;
    _inFlightInstallationId = installation.id;
    future.whenComplete(() {
      if (identical(_inFlightRefresh, future)) {
        _inFlightRefresh = null;
        _inFlightInstallationId = null;
      }
    });
    return future;
  }

  Future<void> _doRefresh(InstallationRecord installation) async {
    final installationId = installation.id;
    final clock = ref.read(clockProvider);
    final baseUri = ServiceRadarApi.normalizeServerAddress(
      installation.serverAddress,
    );
    if (baseUri == null) return;

    final accessToken = await resolveValidAccessToken(
      ref,
      installation: installation,
      baseUri: baseUri,
    );
    if (!ref.mounted ||
        ref.read(activeInstallationProvider)?.id != installationId) {
      return;
    }
    if (accessToken == null) {
      if (_lastLoadedInstallationId == installationId) {
        _lastLoadedInstallationId = null;
      }
      return;
    }

    state = state.copyWith(isLoading: true, clearError: true);

    final nowUtc = clock.now().toUtc();
    final dayStart = nowUtc.subtract(const Duration(hours: 24));
    final hourStart = nowUtc.subtract(const Duration(hours: 1));
    final skipFlows = _isStarRocksRequired(ref.read(bootstrapProvider).value);

    final auth = InstallationApiAuth(
      ref.read(authTokenResolverProvider),
      installation: installation,
      baseUri: baseUri,
    );
    Future<_SafeSrqlResult> safe(String query) =>
        _runSafeSrql(ref, auth: auth, baseUri: baseUri, query: query);

    Future<_SafeSrqlResult> safeOptional(String query) async {
      try {
        return await safe(query);
      } on Object {
        return const _SafeSrqlResult();
      }
    }

    final logErrorsQuery =
        'in:logs $logErrorSeverityFilter ${srqlTimeRange(dayStart, nowUtc)} '
        'sort:timestamp:desc limit:$_homeLogErrorRowLimit';
    final topSenderQuery =
        'in:flows ${srqlTimeRange(hourStart, nowUtc)} '
        'stats:"sum(bytes_total) as total_bytes by src_endpoint_ip" '
        'sort:total_bytes:desc limit:1';

    final staleDevicesFuture = safeOptional(
      SrqlQueryBuilder.devicesNotSeenOver30DaysCount(now: nowUtc),
    );
    final results = await Future.wait([
      safe(SrqlQueryBuilder.devicesByAvailability()), // 0
      safe(SrqlQueryBuilder.devicesByRisk()), // 1
      safe(SrqlQueryBuilder.camerasByState()), // 2
      safe(SrqlQueryBuilder.servicesTotals(time: 'last_1h')), // 3
      safe('in:otel_traces time:last_1h rollup_stats:summary'), // 4
      safe('in:events time:last_12h stats:"count() as total"'), // 5
      safe(
        SrqlQueryBuilder.largeInstallEvents(time: 'last_12h', limit: 20),
      ), // 6
      safe(
        'in:device_availability_history time:last_24h '
        'from_state:available to_state:unavailable '
        'sort:changed_at:desc limit:500',
      ), // 7
      safe(SrqlQueryBuilder.raisedAlerts(time: 'last_24h', limit: 20)), // 8
      safe(logErrorsQuery), // 9
      if (!skipFlows) ...[
        safeOptional(
          SrqlQueryBuilder.trafficOverTime(
            start: dayStart,
            end: nowUtc,
            bucket: '1h',
            limit: 500,
          ),
        ), // 10
        safeOptional(
          SrqlQueryBuilder.trafficTotal(start: hourStart, end: nowUtc),
        ), // 11
        safeOptional(topSenderQuery), // 12
      ],
    ]);

    if (!ref.mounted ||
        ref.read(activeInstallationProvider)?.id != installationId) {
      return;
    }

    final availRes = results[0];
    final riskRes = results[1];
    final camerasRes = results[2];
    final servicesRes = results[3];
    final requestsRes = results[4];
    final eventsCountRes = results[5];
    final events12hRes = results[6];
    final outagesRes = results[7];
    final alerts24hRes = results[8];
    final logErrorsRes = results[9];
    final flowsDayRes = skipFlows ? null : results[10];
    final flowsTotalRes = skipFlows ? null : results[11];
    final flowsTopRes = skipFlows ? null : results[12];
    final staleDevicesRes = await staleDevicesFuture;

    _SafeSrqlResult? logRollupRes;
    if (logErrorsRes.error?.statusCode == 400) {
      logRollupRes = await safe('in:logs time:last_1h rollup_stats:severity');
      if (!ref.mounted ||
          ref.read(activeInstallationProvider)?.id != installationId) {
        return;
      }
    }

    final coreResults = [
      availRes,
      riskRes,
      eventsCountRes,
      events12hRes,
      alerts24hRes,
    ];
    if (coreResults.every((r) => !r.ok)) {
      final firstErr = coreResults
          .map((r) => r.error)
          .whereType<MobileHttpException>()
          .firstOrNull;
      final isOffline =
          firstErr != null &&
          (firstErr.kind == MobileHttpErrorKind.offline ||
              firstErr.kind == MobileHttpErrorKind.timeout);
      state = state.copyWith(
        isLoading: false,
        isOffline: isOffline,
        error: firstErr?.userMessage ?? 'Unable to load overview data.',
      );
      return;
    }

    final prev = state.counts;
    var devicesOnline = prev.devicesOnline;
    var devicesOffline = prev.devicesOffline;
    var devicesTotal = prev.devicesTotal;
    if (availRes.ok) {
      var online = 0;
      var offline = 0;
      var unknown = 0;
      for (final row in availRes.result!.results) {
        final key =
            (asString(row['availability']) ??
                    asString(row['availability_state']) ??
                    '')
                .toLowerCase();
        final count = asInt(row['devices']) ?? 0;
        if (key == 'available' || key == 'online') {
          online += count;
        } else if (key == 'unavailable' || key == 'offline') {
          offline += count;
        } else {
          unknown += count;
        }
      }
      final staleRows = staleDevicesRes.ok
          ? staleDevicesRes.result!.results
          : const <Map<String, Object?>>[];
      final stale = staleRows.isEmpty
          ? 0
          : (asInt(staleRows.first['devices']) ?? 0).clamp(0, offline);
      devicesOnline = online;
      devicesOffline = offline - stale;
      devicesTotal = online + offline + unknown - stale;
    }

    var riskHigh = prev.riskHighCount;
    if (riskRes.ok) {
      riskHigh = 0;
      for (final row in riskRes.result!.results) {
        final level = (asString(row['risk_level']) ?? '').toLowerCase();
        if (level == 'critical' || level == 'high') {
          riskHigh += asInt(row['devices']) ?? 0;
        }
      }
    }

    var camerasOnline = prev.camerasOnline;
    var camerasTotal = prev.camerasTotal;
    if (camerasRes.ok) {
      var online = 0;
      var offline = 0;
      for (final row in camerasRes.result!.results) {
        final key =
            (asString(row['availability_status']) ??
                    asString(row['availability']) ??
                    '')
                .toLowerCase();
        final count = asInt(row['cameras']) ?? 0;
        if (key == 'available' || key == 'online') {
          online += count;
        } else if (key == 'unavailable' ||
            key == 'offline' ||
            key == 'missing') {
          offline += count;
        }
      }
      camerasOnline = online;
      camerasTotal = online + offline;
    }

    var servicesTotal = prev.servicesTotal;
    var servicesUp = prev.servicesUp;
    if (servicesRes.ok) {
      final row = servicesRes.result!.results.firstOrNull;
      if (row != null) {
        final up = asInt(row['available']) ?? 0;
        final down = asInt(row['unavailable']) ?? 0;
        servicesUp = up;
        servicesTotal = asInt(row['total']) ?? (up + down);
      }
    }

    var requestsTotal = prev.requestsTotal;
    var requestsFailed = prev.requestsFailed;
    if (requestsRes.ok) {
      final row = requestsRes.result!.results.firstOrNull;
      if (row != null) {
        requestsTotal = asInt(row['total']) ?? 0;
        requestsFailed = asInt(row['errors']) ?? 0;
      }
    }

    var recentEvents = state.recentEvents;
    var eventsCount = prev.eventsLast12h;
    if (events12hRes.ok) {
      final parsed = <HomeEventItem>[];
      for (final row in events12hRes.result!.results) {
        final deviceMap = asJsonMap(row['device']);
        final deviceHostname =
            asString(row['device_hostname']) ??
            asString(row['hostname']) ??
            asString(deviceMap?['hostname']);
        final deviceUid =
            asString(row['device_uid']) ?? asString(deviceMap?['uid']);
        parsed.add(
          HomeEventItem(
            id: asStringOrEmpty(row['id']),
            title:
                asString(row['message']) ??
                asString(row['title']) ??
                'System event',
            timestamp: asDateTime(row['time']) ?? clock.now(),
            source: asString(row['host']) ?? asString(row['source']),
            severity: AlertSeverity.fromWire(asString(row['severity'])),
            deviceUid: deviceUid,
            deviceHostname: deviceHostname,
            raw: Map<String, Object?>.unmodifiable(row),
          ),
        );
      }
      recentEvents = parsed;
    }
    if (eventsCountRes.ok) {
      final row = eventsCountRes.result!.results.firstOrNull;
      eventsCount = asInt(row?['total']) ?? asInt(row?['count']) ?? eventsCount;
    } else if (events12hRes.ok) {
      eventsCount = recentEvents.length;
    }

    final lanes = <OneDayLaneData>[];
    if (outagesRes.ok) {
      lanes.add(_buildOutagesLane(outagesRes.result!.results, dayStart));
    }
    if (alerts24hRes.ok) {
      lanes.add(_buildAlertsLane(alerts24hRes.result!.results));
    }
    final logLane = _buildLogErrorsLane(
      hourly: logErrorsRes,
      rollupFallback: logRollupRes,
      windowStart: dayStart,
    );
    if (logLane != null) lanes.add(logLane);
    final updatedAt = clock.now();
    HomeTrafficSummary? nextTraffic = state.traffic;
    var clearTraffic = false;
    if (skipFlows ||
        (flowsDayRes != null && _srqlErrorMentionsStarRocks(flowsDayRes))) {
      nextTraffic = null;
      clearTraffic = true;
    } else if (flowsDayRes != null && flowsDayRes.ok) {
      try {
        nextTraffic = _buildHomeTrafficSummary(
          daySeries: flowsDayRes,
          hourTotal: flowsTotalRes,
          topSender: flowsTopRes,
          windowStart: dayStart,
          referenceTime: updatedAt,
        );
      } on Object {
        nextTraffic = null;
      }
      if (nextTraffic == null) {
        clearTraffic = true;
      }
    }

    state = state.copyWith(
      counts: HomeCounts(
        devicesTotal: devicesTotal,
        devicesOnline: devicesOnline,
        devicesOffline: devicesOffline,
        camerasTotal: camerasTotal,
        camerasOnline: camerasOnline,
        servicesTotal: servicesTotal,
        servicesUp: servicesUp,
        requestsTotal: requestsTotal,
        requestsFailed: requestsFailed,
        riskHighCount: riskHigh,
        eventsLast12h: eventsCount,
      ),
      recentEvents: recentEvents,
      traffic: nextTraffic,
      clearTraffic: clearTraffic,
      laneSeries: lanes.isNotEmpty ? lanes : state.laneSeries,
      lastUpdatedAt: updatedAt,
      isLoading: false,
      isOffline: false,
      clearError: true,
    );
  }
}

final homeDataControllerProvider =
    NotifierProvider<HomeDataController, HomeDataState>(HomeDataController.new);
