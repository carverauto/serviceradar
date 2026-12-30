import 'dart:async';

import '../arrow/arrow_decoder.dart';
import '../auth/app_lock.dart';
import '../auth/oauth_session.dart';
import '../models/bootstrap.dart';
import '../models/dashboard.dart';
import '../models/discovery.dart';
import '../models/panel_data.dart';
import '../network/http_transport.dart';
import '../network/serviceradar_api.dart';
import '../storage/installation_store.dart';

part 'app_session_content.dart';

/// Simplified panel state exposed for rendering and contract verification.
class PanelState {
  const PanelState({
    this.text,
    this.error,
    this.message,
    this.layers = const [],
    this.notes = const [],
    this.envelope,
  });

  final String? text;
  final String? error;
  final String? message;
  final List<String> layers;
  final List<String> notes;
  final PanelEnvelope? envelope;
}

class _HeldBrowserCallback {
  const _HeldBrowserCallback({
    required this.installation,
    required this.baseUri,
    required this.endpoints,
    required this.code,
    required this.pkce,
  });

  final InstallationRecord installation;
  final Uri baseUri;
  final OAuthEndpoints endpoints;
  final String code;
  final PkceChallenge pkce;
}

/// Core pure-Dart session state machine driving connection, OAuth2 PKCE sign-in,
/// token refresh, app lock, folder pagination, and dashboard/map loading.
class AppSession {
  AppSession({
    required MobileHttpClient httpClient,
    required InstallationStore store,
    required this._browser,
    required this._appLock,
    Clock clock = const SystemClock(),
    String deviceName = 'ServiceRadar Mobile',
  }) : _store = store,
       _clock = clock,
       api = ServiceRadarApi(httpClient: httpClient, now: clock.now) {
    _auth = OAuthSessionManager(
      api: api,
      store: store,
      clock: clock,
      deviceName: deviceName,
    );
  }

  final ServiceRadarApi api;
  final InstallationStore _store;
  final OAuthBrowserLauncher _browser;
  final AppLockController _appLock;
  final Clock _clock;
  late final OAuthSessionManager _auth;

  String screen = 'connect';
  String? address;
  String? problem;
  String? notice;
  bool _signedIn = false;
  bool _codeExchangeFailed = false;
  bool _pendingStartup = false;
  bool _pendingBootstrap = false;

  InstallationRecord? _activeInstallation;
  List<InstallationRecord> _savedInstallations = const [];
  DiscoveryInfo? _discovery;
  BootstrapInfo? bootstrap;

  // Folder pagination state.
  String? _currentFolder;
  int? _nextPage;
  final List<List<String>> pages = [];

  // Open dashboard state.
  DashboardDetail? openDashboardDetail;
  String? _openDashboardFolder;
  String _openDashboardType = 'authored';
  Map<String, String> variables = {};
  Map<String, PanelState> panels = {};

  _HeldBrowserCallback? _heldBrowserCallback;

  bool get locked => _appLock.isLocked;
  bool get signedIn => _signedIn;
  bool get more => _nextPage != null;
  AppLockController get appLock => _appLock;

  /// While locked, hide saved installations from the UI surface.
  List<String> get visibleInstallations => _appLock.isLocked
      ? const []
      : [for (final rec in _savedInstallations) rec.serverAddress];

  Uri? get _activeBaseUri {
    final addr = address ?? _activeInstallation?.serverAddress;
    return addr == null ? null : ServiceRadarApi.normalizeServerAddress(addr);
  }

  Future<void> start() async {
    await _loadPersisted();
    if (_appLock.isLocked) {
      _pendingStartup = true;
      return;
    }
    if (_activeInstallation == null) {
      screen = 'connect';
      return;
    }
    await _discoverAndLoadActive();
  }

  Future<void> restart() async {
    _resetTransientUi();
    final timeout = await _store.loadLockTimeoutSeconds();
    _appLock.setLockAfterSeconds(timeout);
    _appLock.onRestart();
    await _loadPersisted();
    if (_appLock.isLocked) {
      _pendingStartup = true;
      return;
    }
    if (_activeInstallation == null) {
      screen = 'connect';
      return;
    }
    await _discoverAndLoadActive();
  }

  Future<void> _loadPersisted() async {
    _savedInstallations = await _store.loadInstallations();
    _activeInstallation = await _store.loadActiveInstallation();
    if (_activeInstallation != null) {
      address = _activeInstallation!.serverAddress;
      final tokens = await _store.loadTokens(_activeInstallation!.id);
      _signedIn = tokens != null;
    } else {
      _signedIn = false;
    }
  }

  void _resetTransientUi() {
    problem = null;
    notice = null;
    _discovery = null;
    bootstrap = null;
    _pendingStartup = false;
    _pendingBootstrap = false;
    _heldBrowserCallback = null;
    _codeExchangeFailed = false;
    pages.clear();
    _nextPage = null;
    openDashboardDetail = null;
    variables = {};
    panels = {};
  }

  Future<void> connect(String serverAddress) async {
    if (_appLock.isLocked) return;
    address = serverAddress;
    problem = null;
    notice = null;
    final baseUri = ServiceRadarApi.normalizeServerAddress(serverAddress);
    if (baseUri == null) {
      screen = 'connect';
      problem = ConnectionProblem.invalidAddress.wireName;
      return;
    }
    try {
      final result = await api.discover(baseUri);
      switch (result) {
        case DiscoveryParseFailure(:final problem):
          screen = 'connect';
          this.problem = problem.wireName;
          return;
        case DiscoveryParseSuccess(:final info):
          if (!info.signIn.available) {
            screen = 'connect';
            problem = ConnectionProblem.signInUnavailable.wireName;
            return;
          }
          _discovery = info;
          final record =
              _savedInstallations
                  .where(
                    (r) =>
                        ServiceRadarApi.normalizeServerAddress(
                          r.serverAddress,
                        ) ==
                        baseUri,
                  )
                  .firstOrNull ??
              InstallationRecord(
                id: generateUuidV4(),
                serverAddress: serverAddress,
                displayName: baseUri.host,
              );
          _activeInstallation = record;
          _signedIn = await _store.loadTokens(record.id) != null;
          screen = _signedIn ? 'ready' : 'sign_in';
          notice = null;
          problem = null;
      }
    } on MobileHttpException catch (error) {
      screen = 'connect';
      problem = error.kind.wireName;
    }
  }

  /// Launches the OAuth browser flow.
  ///
  /// When [browserLeaveSeconds] is provided (the user spent that long away in
  /// the browser) and satisfies the lock timeout, the app locks and holds the
  /// callback back until [unlock]. Otherwise the browser flow gives sign-in
  /// grace time.
  Future<void> signIn({int? browserLeaveSeconds}) async {
    if (_appLock.isLocked) return;
    final installation = _activeInstallation;
    final discovery = _discovery;
    final baseUri = _activeBaseUri;
    if (installation == null || discovery == null || baseUri == null) return;

    final pkce = PkceChallenge.generate();
    final state = _auth.generateState();
    final authUri = _auth.buildAuthorizationUri(
      baseUri: baseUri,
      endpoints: discovery.oauth,
      pkce: pkce,
      state: state,
      installationId: installation.id,
    );

    final result = await _browser.authorize(authUri);
    if (browserLeaveSeconds != null) {
      _appLock.onForeground(
        _clock.now(),
        Duration(seconds: browserLeaveSeconds),
      );
    }

    switch (result) {
      case BrowserAuthClosed():
      case BrowserAuthRefused():
        if (!_appLock.isLocked) {
          screen = 'sign_in';
          notice = null;
          problem = null;
        }
        return;
      case BrowserAuthApproved(:final code, state: final callbackState):
        if (callbackState != state) return;
        final pending = _HeldBrowserCallback(
          installation: installation,
          baseUri: baseUri,
          endpoints: discovery.oauth,
          code: code,
          pkce: pkce,
        );
        if (_appLock.isLocked) {
          _heldBrowserCallback = pending;
          return;
        }
        await _exchangePendingCode(pending);
    }
  }

  Future<void> _exchangePendingCode(_HeldBrowserCallback pending) async {
    try {
      await _auth.completeSignIn(
        installation: pending.installation,
        baseUri: pending.baseUri,
        endpoints: pending.endpoints,
        code: pending.code,
        pkce: pending.pkce,
      );
      await _store.upsertInstallation(
        id: pending.installation.id,
        serverAddress: pending.installation.serverAddress,
        displayName: pending.installation.displayName,
      );
      _savedInstallations = await _store.loadInstallations();
      _signedIn = true;
      _codeExchangeFailed = false;
      notice = null;
      problem = null;

      // If the app locked while POST /oauth/token was in flight, keep the
      // saved tokens and defer bootstrap until unlock.
      if (_appLock.isLocked) {
        _pendingBootstrap = true;
        return;
      }
      await _loadBootstrap();
    } on MobileHttpException catch (error) {
      _signedIn = false;
      _codeExchangeFailed = true;
      screen = 'failed';
      problem = error.kind.wireName;
    }
  }

  Future<void> retry() async {
    if (_appLock.isLocked) return;
    if (_codeExchangeFailed) {
      _codeExchangeFailed = false;
      problem = null;
      notice = null;
      screen = 'sign_in';
      return;
    }
    problem = null;
    await _discoverAndLoadActive();
  }

  Future<void> refresh() async {
    if (_appLock.isLocked) return;
    if (_activeInstallation == null || !_signedIn) return;
    await _loadBootstrap();
  }

  Future<void> setLockAfter(int? seconds) async {
    _appLock.setLockAfterSeconds(seconds);
    await _store.saveLockTimeoutSeconds(seconds);
  }

  Future<void> leave(int seconds) async {
    _appLock.onForeground(_clock.now(), Duration(seconds: seconds));
    if (!_appLock.isLocked && _signedIn && _discovery != null) {
      await _loadBootstrap();
    }
  }

  Future<bool> unlock() async {
    final unlocked = await _appLock.unlock();
    if (!unlocked) return false;

    final held = _heldBrowserCallback;
    if (held != null) {
      _heldBrowserCallback = null;
      await _exchangePendingCode(held);
      return true;
    }
    if (_pendingStartup) {
      _pendingStartup = false;
      if (_activeInstallation == null) {
        screen = 'connect';
      } else {
        await _discoverAndLoadActive();
      }
      return true;
    }
    if (_pendingBootstrap) {
      _pendingBootstrap = false;
      await _loadBootstrap();
      return true;
    }
    if (_signedIn && _discovery != null) {
      await _loadBootstrap();
    }
    return true;
  }

  Future<void> _discoverAndLoadActive() async {
    final installation = _activeInstallation;
    final baseUri = _activeBaseUri;
    if (installation == null || baseUri == null) {
      screen = 'connect';
      return;
    }
    try {
      final result = await api.discover(baseUri);
      switch (result) {
        case DiscoveryParseFailure(:final problem):
          screen = 'failed';
          this.problem = problem.wireName;
          return;
        case DiscoveryParseSuccess(:final info):
          _discovery = info;
          if (!_signedIn) {
            screen = 'sign_in';
            return;
          }
          if (_appLock.isLocked) {
            _pendingBootstrap = true;
            return;
          }
          await _loadBootstrap();
      }
    } on MobileHttpException catch (error) {
      screen = 'failed';
      problem = error.kind.wireName;
    }
  }

  Future<void> _loadBootstrap() async {
    if (_appLock.isLocked) {
      _pendingBootstrap = true;
      return;
    }
    final installation = _activeInstallation;
    final baseUri = _activeBaseUri;
    final discovery = _discovery;
    if (installation == null || baseUri == null || discovery == null) return;
    final tokens = await _store.loadTokens(installation.id);
    if (tokens == null) {
      _signedIn = false;
      screen = 'sign_in';
      return;
    }

    try {
      bootstrap = await api.getBootstrap(
        baseUri: baseUri,
        accessToken: tokens.accessToken,
      );
      _signedIn = true;
      problem = null;
      notice = null;
      screen = 'ready';
    } on MobileHttpException catch (error) {
      if (error.kind == MobileHttpErrorKind.httpStatus &&
          error.statusCode == 401) {
        if (_appLock.isLocked) {
          _pendingBootstrap = true;
          return;
        }
        final outcome = await _auth.refresh(
          installation: installation,
          baseUri: baseUri,
          endpoints: discovery.oauth,
        );
        switch (outcome.status) {
          case RefreshStatus.refreshed:
            await _loadBootstrap();
          case RefreshStatus.sessionEnded:
          case RefreshStatus.noToken:
          case RefreshStatus.interrupted:
            _signedIn = false;
            screen = 'sign_in';
            notice = 'session_ended';
          case RefreshStatus.unanswered:
            // Keep existing session and refresh token.
            screen = 'ready';
            _signedIn = true;
        }
        return;
      }
      screen = 'failed';
      problem = error.kind.wireName;
    }
  }

  Future<void> signOut() async {
    final installation = _activeInstallation;
    if (installation != null) {
      await _auth.signOut(
        installation: installation,
        baseUri: _activeBaseUri,
        endpoints: _discovery?.oauth,
      );
    }
    _signedIn = false;
    bootstrap = null;
    screen = 'sign_in';
    notice = null;
    problem = null;
  }
}
