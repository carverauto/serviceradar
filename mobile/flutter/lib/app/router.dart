import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/app_shell.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/features/alerts/alert_detail_screen.dart';
import 'package:serviceradar_mobile/features/alerts/alerts_screen.dart';
import 'package:serviceradar_mobile/features/auth/connect_screen.dart';
import 'package:serviceradar_mobile/features/auth/installations_screen.dart';
import 'package:serviceradar_mobile/features/auth/settings_screen.dart';
import 'package:serviceradar_mobile/features/cameras/cameras.dart';
import 'package:serviceradar_mobile/features/dashboards/dashboards.dart';
import 'package:serviceradar_mobile/features/devices/devices.dart';
import 'package:serviceradar_mobile/features/explore/explore.dart';
import 'package:serviceradar_mobile/features/fieldsurvey/fieldsurvey.dart';
import 'package:serviceradar_mobile/features/home/home_screen.dart';
import 'package:serviceradar_mobile/features/scale/scale.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';
import 'package:serviceradar_mobile/widgets/shift_states.dart';

/// Active authenticated API session resolved from secure storage.
///
/// Returns `null` when signed out or while [AppLockStateNotifier] is locked.
class ActiveApiSession {
  const ActiveApiSession({
    required this.installation,
    required this.baseUri,
    required this.auth,
  });

  final InstallationRecord installation;
  final Uri baseUri;
  final ApiAuth auth;

  SrqlDevicesDataSource devicesSource(ServiceRadarApi api) =>
      SrqlDevicesDataSource(api: api, baseUri: baseUri, auth: auth);

  SrqlTrafficDataSource trafficSource(ServiceRadarApi api) =>
      SrqlTrafficDataSource(api: api, baseUri: baseUri, auth: auth);

  SrqlQuestionResultsDataSource questionSource(ServiceRadarApi api) =>
      SrqlQuestionResultsDataSource(api: api, baseUri: baseUri, auth: auth);

  CameraApi cameraApi(
    ServiceRadarApi api,
    MobileHttpClient httpClient, {
    Future<T> Function<T>(Future<T> Function() action)? requestGate,
    DateTime Function()? now,
  }) => CameraApi(
    api: api,
    httpClient: httpClient,
    baseUri: baseUri,
    auth: auth,
    requestGate: requestGate,
    now: now,
  );
}

/// Resolves the active server URI and its per-request token boundary (`null`
/// when locked/signed out).
final activeApiSessionProvider = FutureProvider<ActiveApiSession?>((ref) async {
  ref.watch(signOutGenerationProvider);
  if (ref.watch(appLockStateProvider).isLocked) return null;
  final installation = ref.watch(activeInstallationProvider);
  if (installation == null) return null;
  final baseUri = ServiceRadarApi.normalizeServerAddress(
    installation.serverAddress,
  );
  if (baseUri == null) return null;
  // Watch the store so test overrides invalidate this session cleanly.
  ref.watch(installationStoreProvider);
  final resolver = ref.watch(authTokenResolverProvider);
  final accessToken = await resolver.resolve(
    installation: installation,
    baseUri: baseUri,
  );
  if (accessToken == null || accessToken.isEmpty) return null;
  return ActiveApiSession(
    installation: installation,
    baseUri: baseUri,
    auth: InstallationApiAuth(
      resolver,
      installation: installation,
      baseUri: baseUri,
    ),
  );
});

/// Memoized SRQL devices data source derived from the active session and API.
final devicesDataSourceProvider = Provider<SrqlDevicesDataSource?>((ref) {
  final session = ref.watch(activeApiSessionProvider).value;
  if (session == null) return null;
  return session.devicesSource(ref.watch(serviceRadarApiProvider));
});

/// Memoized SRQL traffic data source derived from the active session and API.
final trafficDataSourceProvider = Provider<SrqlTrafficDataSource?>((ref) {
  final session = ref.watch(activeApiSessionProvider).value;
  if (session == null) return null;
  return session.trafficSource(ref.watch(serviceRadarApiProvider));
});

/// Memoized SRQL question results data source derived from the active session
/// and API.
final questionResultsDataSourceProvider =
    Provider<SrqlQuestionResultsDataSource?>((ref) {
      final session = ref.watch(activeApiSessionProvider).value;
      if (session == null) return null;
      return session.questionSource(ref.watch(serviceRadarApiProvider));
    });

/// Saved questions are scoped to the active installation: they are discarded
/// when it changes, and sign-out invalidates them.
final savedQuestionsControllerProvider = Provider<SavedQuestionsController>((
  ref,
) {
  ref.watch(activeInstallationProvider.select((rec) => rec?.id));
  ref.watch(signOutGenerationProvider);
  final controller = SavedQuestionsController();
  ref.onDispose(controller.dispose);
  return controller;
});

/// Camera API scoped to the active authenticated session.
final cameraApiProvider = Provider<CameraApi?>((ref) {
  ref.watch(activeInstallationProvider.select((rec) => rec?.id));
  ref.watch(signOutGenerationProvider);
  final session = ref.watch(activeApiSessionProvider).value;
  if (session == null) return null;
  final lock = ref.watch(appLockControllerProvider);
  final clock = ref.watch(clockProvider);
  return session.cameraApi(
    ref.watch(serviceRadarApiProvider),
    ref.watch(mobileHttpClientProvider),
    requestGate: lock.runWhenUnlocked,
    now: clock.now,
  );
});

/// Snapshot/thumbnail queue scoped per installation and wiped on sign-out or
/// installation switch.
final cameraSnapshotQueueProvider = Provider<CameraSnapshotQueue?>((ref) {
  ref.watch(activeInstallationProvider.select((rec) => rec?.id));
  ref.watch(signOutGenerationProvider);
  final cameraApi = ref.watch(cameraApiProvider);
  if (cameraApi == null) return null;
  final clock = ref.watch(clockProvider);
  final queue = CameraSnapshotQueue(api: cameraApi, now: clock.now);
  ref.onDispose(queue.dispose);
  return queue;
});

final fieldSurveyChannelProvider = Provider<FieldSurveyChannel>(
  (ref) => FieldSurveyChannel(),
);

/// Route path constants shared across navigation callbacks and tests.
abstract final class AppRoutes {
  static const connect = '/connect';
  static const installations = '/installations';
  static const app = '/app';
  static const settings = '/settings';
  static const fieldSurvey = '/fieldsurvey';
  static const dashboards = '/dashboards';
  static const traffic = '/explore/traffic';
  static const trafficDetail = '/explore/traffic/detail';
  static const question = '/explore/question';
  static const deviceGroup = '/devices/group';
  static const cameraDetail = '/cameras/:id';
  static const scaleAlerts = '/scale/alerts';
  static const scaleAnomalies = '/scale/anomalies';
  static const scaleBgp = '/scale/bgp';
  static const scaleEvents = '/scale/events';
  static const scalePorts = '/scale/ports';
  static const scaleRequests = '/scale/requests';
  static const scaleWeaknesses = '/scale/weaknesses';
}

class DeviceGroupRouteArgs {
  const DeviceGroupRouteArgs({
    required this.title,
    required this.devices,
    this.isQuiet30d = false,
  });

  final String title;
  final List<DeviceRecord> devices;
  final bool isQuiet30d;
}

class DevicePortsRouteArgs {
  const DevicePortsRouteArgs({
    required this.deviceName,
    required this.ports,
    this.neighborUids = const <String>{},
    this.starredPortUids = const <String>{},
    this.portClasses = const <String, String>{},
    this.portNeighbors = const <String, String>{},
  });

  final String deviceName;
  final List<InterfaceRecord> ports;
  final Set<String> neighborUids;
  final Set<String> starredPortUids;
  final Map<String, String> portClasses;
  final Map<String, String> portNeighbors;
}

class PortDetailRouteArgs {
  const PortDetailRouteArgs({
    required this.deviceName,
    required this.classifiedPort,
    this.isStarred = false,
  });

  final String deviceName;
  final ClassifiedPort classifiedPort;
  final bool isStarred;
}

class TrafficDetailRouteArgs {
  const TrafficDetailRouteArgs({
    required this.title,
    required this.windowStart,
    required this.windowEnd,
    required this.range,
    this.filterClause,
  });

  final String title;
  final DateTime windowStart;
  final DateTime windowEnd;
  final TrafficTimeRange range;
  final String? filterClause;
}

class _RouterRefreshNotifier extends ChangeNotifier {
  void refresh() => notifyListeners();
}

ShellTab _tabFromQuery(String? raw) => switch (raw) {
  'alerts' => ShellTab.alerts,
  'devices' => ShellTab.devices,
  'cameras' => ShellTab.cameras,
  'explore' => ShellTab.explore,
  _ => ShellTab.home,
};

void _openScalePort(BuildContext context, ScalePortRecord record) {
  final port = record.port;
  if (port.deviceId.isEmpty || port.interfaceUid.isEmpty) return;
  context.push(
    '/devices/${Uri.encodeComponent(port.deviceId)}'
    '/ports/${Uri.encodeComponent(port.interfaceUid)}',
    extra: PortDetailRouteArgs(
      deviceName: record.displayDevice,
      classifiedPort: ClassifiedPort(
        port: InterfaceRecord(
          deviceId: port.deviceId,
          interfaceUid: port.interfaceUid,
          ifIndex: record.ifIndex,
          ifName: port.ifName,
          ifAlias: port.ifAlias,
          ifAdminStatus: port.ifAdminStatus,
          ifOperStatus: port.ifOperStatus,
          speedBps: port.speedBps,
          inErrors: port.inErrors,
          outErrors: port.outErrors,
          favorited: port.favorited,
        ),
        neighborName: record.neighborName,
        noticedAt: record.noticedAt,
      ),
      isStarred: port.favorited,
    ),
  );
}

String _routeForScaleTopic(ExploreScaleTopic topic) => switch (topic) {
  ExploreScaleTopic.requests ||
  ExploreScaleTopic.services ||
  ExploreScaleTopic.websites => AppRoutes.scaleRequests,
  ExploreScaleTopic.portsThatMatter => AppRoutes.scalePorts,
  ExploreScaleTopic.openAlerts => AppRoutes.scaleAlerts,
  ExploreScaleTopic.bgpPeers => AppRoutes.scaleBgp,
  ExploreScaleTopic.events => AppRoutes.scaleEvents,
  ExploreScaleTopic.anomalies => AppRoutes.scaleAnomalies,
  ExploreScaleTopic.weaknesses => AppRoutes.scaleWeaknesses,
  ExploreScaleTopic.logs ||
  ExploreScaleTopic.agentsGateways => AppRoutes.question,
};

void _pinDashboard(WidgetRef ref, DashboardDetail detail, String type) {
  unawaited(
    ref
        .read(installationsProvider.notifier)
        .setHomeDashboard(
          HomeDashboardChoice(id: detail.id, type: type, title: detail.title),
        ),
  );
}

void _unpinDashboard(WidgetRef ref) {
  unawaited(
    ref
        .read(installationsProvider.notifier)
        .setHomeDashboard(overviewHomeDashboard),
  );
}

bool _flowsMissingStarRocks(BootstrapInfo? bootstrap) {
  final feature = bootstrap?.features[MobileFeatureId.flows.wireName];
  return feature != null &&
      !feature.available &&
      feature.reason == FeatureUnavailableReason.starrocksRequired;
}

/// Builds the full [GoRouter] wiring every ServiceRadar Mobile screen.
final appRouterProvider = Provider<GoRouter>((ref) {
  final refreshNotifier = _RouterRefreshNotifier();
  ref.onDispose(refreshNotifier.dispose);

  ref.listen(installationsProvider, (_, _) => refreshNotifier.refresh());
  ref.listen(activeApiSessionProvider, (_, _) => refreshNotifier.refresh());
  ref.listen(appLockStateProvider, (_, _) => refreshNotifier.refresh());

  final router = GoRouter(
    initialLocation: AppRoutes.app,
    refreshListenable: refreshNotifier,
    redirect: (context, state) {
      final loc = state.matchedLocation;
      final isPublic =
          loc == AppRoutes.connect || loc == AppRoutes.installations;
      if (ref.read(appLockStateProvider).isLocked) return null;
      if (ref.read(installationsProvider).isLoading) return null;
      final sessionAsync = ref.read(activeApiSessionProvider);
      if (sessionAsync.isLoading) return null;
      final hasSession = sessionAsync.value != null;
      if (!hasSession && !isPublic) {
        return ref.read(sessionEndedNoticeProvider).take()
            ? '${AppRoutes.connect}?notice=session_ended'
            : AppRoutes.connect;
      }
      if (hasSession &&
          loc == AppRoutes.connect &&
          state.uri.queryParameters['add'] != '1') {
        return AppRoutes.app;
      }
      return null;
    },
    routes: <RouteBase>[
      GoRoute(
        path: AppRoutes.connect,
        builder: (context, state) => ConnectScreen(
          initialNotice: state.uri.queryParameters['notice'],
          onSignedIn: () {
            ref.invalidate(activeApiSessionProvider);
            context.go(AppRoutes.app);
          },
          onManageInstallations: () => context.push(AppRoutes.installations),
        ),
      ),
      GoRoute(
        path: AppRoutes.installations,
        builder: (context, state) => InstallationsScreen(
          onAddServer: () => context.go('${AppRoutes.connect}?add=1'),
          onSelected: (_) {
            ref.invalidate(activeApiSessionProvider);
            context.go(AppRoutes.app);
          },
        ),
      ),
      GoRoute(
        path: AppRoutes.app,
        builder: (context, state) => _AppShellRoute(
          initialTab: _tabFromQuery(state.uri.queryParameters['tab']),
        ),
      ),
      GoRoute(
        path: '/alerts/:id',
        builder: (context, state) => AlertDetailScreen(
          alertId: state.pathParameters['id'] ?? '',
          initialAlert: state.extra is AlertRecord
              ? state.extra! as AlertRecord
              : null,
          onOpenDevice: (uid) =>
              context.push('/devices/${Uri.encodeComponent(uid)}'),
        ),
      ),
      GoRoute(
        path: AppRoutes.deviceGroup,
        builder: (context, state) {
          final args = state.extra is DeviceGroupRouteArgs
              ? state.extra! as DeviceGroupRouteArgs
              : const DeviceGroupRouteArgs(title: 'Devices', devices: []);
          return _SessionGate(
            builder: (ctx, r, s, api) => DeviceGroupScreen(
              title: args.title,
              devices: args.devices,
              isQuiet30d: args.isQuiet30d,
              now: r.watch(clockProvider).now(),
              dataSource:
                  r.watch(devicesDataSourceProvider) ?? s.devicesSource(api),
              onOpenDevice: (d) =>
                  ctx.push('/devices/${Uri.encodeComponent(d.uid)}', extra: d),
            ),
          );
        },
      ),
      GoRoute(
        path: '/devices/:uid',
        builder: (context, state) {
          final uid = state.pathParameters['uid'] ?? '';
          final device = state.extra is DeviceRecord
              ? state.extra! as DeviceRecord
              : DeviceRecord(uid: uid);
          return _SessionGate(
            builder: (ctx, r, s, api) {
              final store = r.read(installationStoreProvider);
              final installationId = s.installation.id;
              return DeviceDetailScreen(
                device: device,
                now: r.watch(clockProvider).now(),
                dataSource:
                    r.watch(devicesDataSourceProvider) ?? s.devicesSource(api),
                onOpenAlert: (a) =>
                    ctx.push('/alerts/${Uri.encodeComponent(a.id)}', extra: a),
                loadStarred: () async =>
                    (await store.loadStarredDeviceUids(installationId))
                        .contains(device.uid),
                onStarredChanged: (starred) => store.setDeviceStarred(
                  installationId,
                  device.uid,
                  starred: starred,
                ),
              );
            },
          );
        },
      ),
      GoRoute(
        path: '/devices/:uid/ports',
        builder: (context, state) {
          final uid = state.pathParameters['uid'] ?? '';
          final args = state.extra is DevicePortsRouteArgs
              ? state.extra! as DevicePortsRouteArgs
              : DevicePortsRouteArgs(deviceName: uid, ports: const []);
          return _SessionGate(
            builder: (_, r, s, api) => DevicePortsScreen(
              deviceUid: uid,
              deviceName: args.deviceName,
              ports: args.ports,
              neighborUids: args.neighborUids,
              starredPortUids: args.starredPortUids,
              portClasses: args.portClasses,
              portNeighbors: args.portNeighbors,
              now: r.watch(clockProvider).now(),
              dataSource:
                  r.watch(devicesDataSourceProvider) ?? s.devicesSource(api),
            ),
          );
        },
      ),
      GoRoute(
        path: '/devices/:uid/ports/:ifUid',
        builder: (context, state) {
          final uid = state.pathParameters['uid'] ?? '';
          final ifUid = state.pathParameters['ifUid'] ?? '';
          final args = state.extra is PortDetailRouteArgs
              ? state.extra! as PortDetailRouteArgs
              : PortDetailRouteArgs(
                  deviceName: uid,
                  classifiedPort: ClassifiedPort(
                    port: InterfaceRecord(deviceId: uid, interfaceUid: ifUid),
                  ),
                );
          return _SessionGate(
            builder: (_, r, s, api) => PortDetailScreen(
              deviceUid: uid,
              deviceName: args.deviceName,
              classifiedPort: args.classifiedPort,
              isStarred: args.isStarred,
              now: r.watch(clockProvider).now(),
              dataSource:
                  r.watch(devicesDataSourceProvider) ?? s.devicesSource(api),
            ),
          );
        },
      ),
      GoRoute(
        path: AppRoutes.cameraDetail,
        builder: (context, state) {
          final cameraId = state.pathParameters['id'] ?? '';
          final initialCamera = state.extra is CameraSource
              ? state.extra! as CameraSource
              : null;
          return _SessionGate(
            builder: (ctx, r, s, _) {
              final cameraApi = r.watch(cameraApiProvider);
              final snapshotQueue = r.watch(cameraSnapshotQueueProvider);
              if (cameraApi == null || snapshotQueue == null) {
                return Scaffold(
                  backgroundColor: ShiftPalette.of(ctx).colors.canvas,
                  body: const Center(child: CircularProgressIndicator()),
                );
              }
              final bootstrap = r.watch(bootstrapProvider).value;
              final liveRegistry = r.watch(cameraLiveSessionRegistryProvider);
              if (initialCamera != null) {
                return CameraDetailScreen(
                  camera: initialCamera,
                  api: cameraApi,
                  snapshotQueue: snapshotQueue,
                  baseUri: s.baseUri,
                  bootstrap: bootstrap,
                  liveRegistry: liveRegistry,
                  now: r.watch(clockProvider).now(),
                );
              }
              return CameraDetailRouteLoader(
                cameraId: cameraId,
                api: cameraApi,
                snapshotQueue: snapshotQueue,
                baseUri: s.baseUri,
                bootstrap: bootstrap,
                liveRegistry: liveRegistry,
              );
            },
          );
        },
      ),
      GoRoute(
        path: AppRoutes.dashboards,
        builder: (context, state) => _SessionGate(
          builder: (ctx, r, s, api) {
            return DashboardsScreen(
              api: api,
              baseUri: s.baseUri,
              auth: s.auth,
              initialFolder: state.uri.queryParameters['folder'],
              onOpenDashboard: (summary) {
                final q = Uri(
                  queryParameters: {
                    if (summary.folderId?.isNotEmpty == true)
                      'folder': summary.folderId!,
                    if (summary.title.isNotEmpty) 'title': summary.title,
                  },
                ).query;
                ctx.push(
                  '/dashboards/${Uri.encodeComponent(summary.type)}'
                  '/${Uri.encodeComponent(summary.id)}${q.isEmpty ? '' : '?$q'}',
                );
              },
            );
          },
        ),
      ),
      GoRoute(
        path: '/dashboards/:type/:id',
        builder: (context, state) {
          final type = state.pathParameters['type'] ?? 'authored';
          final id = state.pathParameters['id'] ?? '';
          return _SessionGate(
            builder: (_, r, s, api) {
              final pinned = r.watch(homeDashboardChoiceProvider);
              return DashboardDetailScreen(
                api: api,
                baseUri: s.baseUri,
                auth: s.auth,
                dashboardId: id,
                dashboardType: type,
                folder: state.uri.queryParameters['folder'],
                initialTitle: state.uri.queryParameters['title'],
                isPinnedHome: pinned?.id == id && pinned?.type == type,
                onPinHome: (detail) => _pinDashboard(r, detail, type),
                onUnpinHome: () => _unpinDashboard(r),
              );
            },
          );
        },
      ),
      GoRoute(
        path: AppRoutes.traffic,
        builder: (context, state) => _SessionGate(
          builder: (_, r, s, api) => TrafficScreen(
            starRocksRequired: _flowsMissingStarRocks(
              r.watch(bootstrapProvider).value,
            ),
            now: r.watch(clockProvider).now(),
            dataSource:
                r.watch(trafficDataSourceProvider) ?? s.trafficSource(api),
          ),
        ),
      ),
      GoRoute(
        path: AppRoutes.trafficDetail,
        builder: (context, state) {
          final now = DateTime.now().toUtc();
          final args = state.extra is TrafficDetailRouteArgs
              ? state.extra! as TrafficDetailRouteArgs
              : TrafficDetailRouteArgs(
                  title: 'Traffic',
                  windowStart: now.subtract(const Duration(hours: 1)),
                  windowEnd: now,
                  range: TrafficTimeRange.last1h,
                );
          return _SessionGate(
            builder: (_, r, s, api) => TrafficDetailScreen(
              title: args.title,
              windowStart: args.windowStart,
              windowEnd: args.windowEnd,
              range: args.range,
              filterClause: args.filterClause,
              dataSource:
                  r.watch(trafficDataSourceProvider) ?? s.trafficSource(api),
            ),
          );
        },
      ),
      GoRoute(
        path: AppRoutes.question,
        builder: (context, state) {
          final fromExtra = state.extra is SentenceQuestion
              ? state.extra! as SentenceQuestion
              : null;
          final rawQ = state.uri.queryParameters['q'];
          final question =
              fromExtra ??
              (rawQ != null ? SentenceQuestion.parse(rawQ) : null) ??
              SentenceQuestion(kind: QuestionKind.logs, time: 'time:last_1h');
          return _SessionGate(
            builder: (_, r, s, api) => QuestionResultsScreen(
              initialQuestion: question,
              savedQuestions: r.watch(savedQuestionsControllerProvider),
              now: r.watch(clockProvider).now(),
              dataSource:
                  r.watch(questionResultsDataSourceProvider) ??
                  s.questionSource(api),
            ),
          );
        },
      ),
      GoRoute(
        path: AppRoutes.scaleAlerts,
        builder: (context, state) => _ScaleRouteLoader<List<AlertRecord>>(
          title: 'Alerts',
          query: SrqlQueryBuilder.openAlerts(limit: 100),
          fallbackQuery:
              'in:alerts $openAlertStatuses sort:triggered_at:desc limit:100',
          parse: (rows) =>
              rows.map(AlertRecord.fromJson).toList()
                ..sort((a, b) => a.severity.compareTo(b.severity)),
          builder: (ctx, alerts, now) => ScaleAlertsScreen(
            alerts: alerts,
            now: now,
            onAlertTap: (a) =>
                ctx.push('/alerts/${Uri.encodeComponent(a.id)}', extra: a),
            onBatchAction: (action, selected) => ref
                .read(alertsControllerProvider.notifier)
                .performBatchAction(
                  alertIds: [for (final a in selected) a.id],
                  action: action,
                  snoozeDuration: action == AlertActionType.snooze
                      ? const Duration(hours: 1)
                      : null,
                ),
          ),
        ),
      ),
      GoRoute(
        path: AppRoutes.scaleAnomalies,
        builder: (context, state) => _ScaleRouteLoader<List<ScaleAnomalyItem>>(
          title: 'Anomalies',
          query: SrqlQueryBuilder.largeInstallAnomaliesOpen(),
          fallbackQuery: 'in:anomaly_episodes status:open limit:100',
          parse: (rows) => rows
              .map((r) => ScaleAnomalyItem(episode: AnomalyEpisode.fromJson(r)))
              .toList(),
          builder: (_, items, now) => _SessionGate(
            builder: (_, r, session, _) => ScaleAnomaliesScreen(
              anomalies: items,
              now: now,
              loadEvidence: (item) => _loadAnomalyEvidence(r, session, item),
            ),
          ),
        ),
      ),
      GoRoute(
        path: AppRoutes.scaleBgp,
        builder: (context, state) => _ScaleRouteLoader<List<ScaleBgpPeer>>(
          title: 'BGP peers',
          load: _loadBgpPeers,
          builder: (_, peers, now) => ScaleBgpScreen(peers: peers, now: now),
        ),
      ),
      GoRoute(
        path: AppRoutes.scaleEvents,
        builder: (context, state) => const _ScaleEventsRoute(),
      ),
      GoRoute(
        path: AppRoutes.scalePorts,
        builder: (context, state) => _ScaleRouteLoader<List<ScalePortRecord>>(
          title: 'Ports that matter',
          query: SrqlQueryBuilder.largeInstallPortsDown(),
          fallbackQuery:
              'in:interfaces if_admin_status:1 if_oper_status:2 limit:100',
          parse: (rows) => rows.map(ScalePortRecord.fromSrqlRow).toList(),
          builder: (ctx, ports, _) => ScalePortsScreen(
            ports: ports,
            onPortTap: (p) => _openScalePort(ctx, p),
            onStarPortsRequested: () => ctx.go('${AppRoutes.app}?tab=devices'),
          ),
        ),
      ),
      GoRoute(
        path: AppRoutes.scaleRequests,
        builder: (context, state) => _ScaleRouteLoader<List<ScaleServiceStat>>(
          title: 'Requests',
          load: _loadRequestStats,
          builder: (_, services, _) => ScaleRequestsScreen(services: services),
        ),
      ),
      GoRoute(
        path: AppRoutes.scaleWeaknesses,
        builder: (context, state) => _ScaleRouteLoader<ScaleWeaknessSummary>(
          title: 'Weaknesses',
          load: _loadWeaknessSummary,
          builder: (_, summary, _) => Consumer(
            builder: (_, r, _) => ScaleWeaknessesScreen(
              summary: summary,
              starRocksAvailable: !_flowsMissingStarRocks(
                r.watch(bootstrapProvider).value,
              ),
            ),
          ),
        ),
      ),
      GoRoute(
        path: AppRoutes.settings,
        builder: (context, state) => SettingsScreen(
          onOpenInstallations: () => context.push(AppRoutes.installations),
          onOpenFieldSurvey: () => context.push(AppRoutes.fieldSurvey),
          onSignedOut: () {
            ref.invalidate(activeApiSessionProvider);
            context.go(AppRoutes.connect);
          },
        ),
      ),
      GoRoute(
        path: AppRoutes.fieldSurvey,
        builder: (context, state) => _SessionGate(
          builder: (_, r, s, _) => FieldSurveyScreen(
            channel: r.watch(fieldSurveyChannelProvider),
            serverUrl: s.baseUri,
            auth: s.auth,
          ),
        ),
      ),
    ],
  );
  ref.onDispose(router.dispose);
  return router;
});

class _SessionGate extends ConsumerWidget {
  const _SessionGate({required this.builder});

  final Widget Function(
    BuildContext context,
    WidgetRef ref,
    ActiveApiSession session,
    ServiceRadarApi api,
  )
  builder;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final locked = ref.watch(appLockStateProvider).isLocked;
    final session = ref.watch(activeApiSessionProvider).value;
    if (locked || session == null) {
      return Scaffold(
        backgroundColor: ShiftPalette.of(context).colors.canvas,
        body: const Center(child: CircularProgressIndicator()),
      );
    }
    return builder(context, ref, session, ref.watch(serviceRadarApiProvider));
  }
}

class _AppShellRoute extends ConsumerStatefulWidget {
  const _AppShellRoute({required this.initialTab});

  final ShellTab initialTab;

  @override
  ConsumerState<_AppShellRoute> createState() => _AppShellRouteState();
}

class _AppShellRouteState extends ConsumerState<_AppShellRoute> {
  late ShellTab _tab;
  int _shellRevision = 0;
  String? _lastLoadedInstallationId;

  @override
  void initState() {
    super.initState();
    _tab = widget.initialTab;
  }

  @override
  void didUpdateWidget(covariant _AppShellRoute oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialTab != widget.initialTab) {
      _tab = widget.initialTab;
      _shellRevision++;
    }
  }

  void _ensureInitialDataLoaded(ActiveApiSession session) {
    if (_lastLoadedInstallationId == session.installation.id) return;
    _lastLoadedInstallationId = session.installation.id;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(ref.read(homeDataControllerProvider.notifier).refresh());
      unawaited(ref.read(alertsControllerProvider.notifier).refresh());
    });
  }

  void _jumpToTab(ShellTab tab) => setState(() {
    _tab = tab;
    _shellRevision++;
  });

  void _openScaleTopic(BuildContext context, ExploreScaleTopic topic) {
    final route = _routeForScaleTopic(topic);
    if (topic == ExploreScaleTopic.logs) {
      context.push(
        route,
        extra: SentenceQuestion(kind: QuestionKind.logs, time: 'time:last_1h'),
      );
    } else if (topic == ExploreScaleTopic.agentsGateways) {
      context.push(
        route,
        extra: SentenceQuestion(
          kind: QuestionKind.agents,
          time: 'time:last_24h',
        ),
      );
    } else {
      context.push(route);
    }
  }

  @override
  Widget build(BuildContext context) {
    return _SessionGate(
      builder: (context, ref, session, api) {
        _ensureInitialDataLoaded(session);
        final bootstrap = ref.watch(bootstrapProvider).value;
        final now = ref.watch(clockProvider).now();
        return AppShell(
          key: ValueKey<int>(_shellRevision),
          initialTab: _tab,
          onTabChanged: (next) => _tab = next,
          bootstrapOverride: bootstrap,
          homeBuilder: (_) => HomeScreen(
            onOpenAlert: (a) =>
                context.push('/alerts/${Uri.encodeComponent(a.id)}', extra: a),
            onOpenAlertsTab: () => _jumpToTab(ShellTab.alerts),
            onOpenDevicesTab: () => _jumpToTab(ShellTab.devices),
            onOpenCamerasTab: () => _jumpToTab(ShellTab.cameras),
            onOpenExploreTab: () => _jumpToTab(ShellTab.explore),
            onOpenTraffic: () => context.push(AppRoutes.traffic),
            onOpenLogs: () => context.push(
              AppRoutes.question,
              extra: SentenceQuestion(
                kind: QuestionKind.logs,
                conditions: const <String, QuestionCondition>{
                  'level': QuestionCondition(values: <String>['error']),
                },
                time: 'time:last_1h',
              ),
            ),
            onOpenEvents: () => context.push(AppRoutes.scaleEvents),
            onOpenRequests: () => context.push(AppRoutes.scaleRequests),
            onOpenWeaknesses: () => context.push(AppRoutes.scaleWeaknesses),
            onOpenServices: () => context.push(AppRoutes.scaleRequests),
            onOpenSettings: () => context.push(AppRoutes.settings),
            onOpenEventDevice: (uid) =>
                context.push('/devices/${Uri.encodeComponent(uid)}'),
            pinnedDashboardBuilder: (choice) => DashboardPanelsInline(
              key: ValueKey<String>(
                '${session.installation.id}/${choice.type}/${choice.id}',
              ),
              api: api,
              baseUri: session.baseUri,
              auth: session.auth,
              dashboardId: choice.id,
              dashboardType: choice.type,
            ),
          ),
          alertsBuilder: (_) => AlertsScreen(
            onOpenAlert: (a) =>
                context.push('/alerts/${Uri.encodeComponent(a.id)}', extra: a),
          ),
          devicesBuilder: (_) => DevicesScreen(
            dataSource:
                ref.watch(devicesDataSourceProvider) ??
                session.devicesSource(api),
            now: now,
            onOpenDevice: (d) => context.push(
              '/devices/${Uri.encodeComponent(d.uid)}',
              extra: d,
            ),
          ),
          camerasBuilder: (_) {
            final cameraApi = ref.watch(cameraApiProvider);
            final snapshotQueue = ref.watch(cameraSnapshotQueueProvider);
            if (cameraApi == null || snapshotQueue == null) {
              return const Center(child: CircularProgressIndicator());
            }
            return CamerasScreen(
              api: cameraApi,
              snapshotQueue: snapshotQueue,
              bootstrap: bootstrap,
              onOpenCamera: (camera) => context.push(
                '/cameras/${Uri.encodeComponent(camera.id)}',
                extra: camera,
              ),
            );
          },
          exploreBuilder: (_) => ExploreScreen(
            bootstrap: bootstrap,
            api: api,
            baseUri: session.baseUri,
            auth: session.auth,
            trafficDataSource:
                ref.watch(trafficDataSourceProvider) ??
                session.trafficSource(api),
            questionDataSource:
                ref.watch(questionResultsDataSourceProvider) ??
                session.questionSource(api),
            savedQuestions: ref.watch(savedQuestionsControllerProvider),
            now: now,
            onOpenTraffic: () => context.push(AppRoutes.traffic),
            onOpenDashboards: () => context.push(AppRoutes.dashboards),
            onOpenDashboard: (summary) {
              final q = Uri(
                queryParameters: {
                  if (summary.folderId?.isNotEmpty == true)
                    'folder': summary.folderId!,
                  if (summary.title.isNotEmpty) 'title': summary.title,
                },
              ).query;
              context.push(
                '/dashboards/${Uri.encodeComponent(summary.type)}'
                '/${Uri.encodeComponent(summary.id)}${q.isEmpty ? '' : '?$q'}',
              );
            },
            onOpenScalePage: (topic) => _openScaleTopic(context, topic),
            onOpenQuestion: (q) => context.push(AppRoutes.question, extra: q),
          ),
        );
      },
    );
  }
}

bool _isBadRequest(Object err) =>
    err is MobileHttpException && err.statusCode == 400;

Future<ScaleAnomalyItem> _loadAnomalyEvidence(
  WidgetRef ref,
  ActiveApiSession session,
  ScaleAnomalyItem item,
) async {
  final center = item.effectiveAnomalyAt;
  if (center == null || item.episode.episodeUid.isEmpty) return item;
  final rows = await _runScaleSrql(
    ref,
    session,
    SrqlQueryBuilder.anomalyEvidence(
      item.episode.episodeUid,
      start: center.subtract(item.windowHalfSpan),
      end: center.add(item.windowHalfSpan),
    ),
  );
  return item.withTransitions(rows.map(AnomalyTransition.fromJson).toList());
}

Future<List<ScaleBgpPeer>> _loadBgpPeers(_ScaleSrqlRunner run) async {
  final List<Map<String, Object?>> sessions;
  try {
    sessions = await run(SrqlQueryBuilder.largeInstallBgpPeers());
  } catch (err) {
    if (!_isBadRequest(err)) rethrow;
    return ScaleBgpPeer.fromEventRows(
      await run(SrqlQueryBuilder.largeInstallBgpEventsFallback()),
    );
  }
  var flaps = const <Map<String, Object?>>[];
  try {
    flaps = await run(SrqlQueryBuilder.largeInstallBgpFlaps());
  } catch (err) {
    if (!_isBadRequest(err)) rethrow;
  }
  return ScaleBgpPeer.fromSessionRows(sessions, flaps);
}

Future<List<ScaleServiceStat>> _loadRequestStats(_ScaleSrqlRunner run) async {
  try {
    final results = await Future.wait(<Future<List<Map<String, Object?>>>>[
      run(SrqlQueryBuilder.largeInstallRequestServices()),
      run(SrqlQueryBuilder.largeInstallRequestOperations()),
    ]);
    return ScaleServiceStat.fromStatsRows(results[0], results[1]);
  } catch (err) {
    if (!_isBadRequest(err)) rethrow;
  }
  final rows = await run(
    'in:otel_trace_summaries time:last_1h sort:timestamp:desc limit:500',
    fallback: 'in:otel_traces time:last_1h sort:timestamp:desc limit:500',
  );
  return ScaleServiceStat.aggregateTraces(
    rows.map((r) {
      final normalized = Map<String, Object?>.of(r);
      normalized['root_service_name'] ??= r['service_name'];
      normalized['root_span_name'] ??= r['name'];
      if (normalized['duration_ms'] == null) {
        final start = asBigInt(r['start_time_unix_nano']);
        final end = asBigInt(r['end_time_unix_nano']);
        if (start != null && end != null && end >= start) {
          normalized['duration_ms'] = (end - start).toDouble() / 1e6;
        }
      }
      return TraceSummary.fromJson(normalized);
    }).toList(),
  );
}

Future<ScaleWeaknessSummary> _loadWeaknessSummary(_ScaleSrqlRunner run) async {
  try {
    final results = await Future.wait(<Future<List<Map<String, Object?>>>>[
      run(SrqlQueryBuilder.largeInstallWeaknessTotals()),
      run(SrqlQueryBuilder.largeInstallWeaknessKevTotals()),
      run(SrqlQueryBuilder.largeInstallWeaknessesByCve()),
      run(SrqlQueryBuilder.largeInstallWeaknessesByPackageFix()),
    ]);
    return ScaleWeaknessSummary.fromStats(
      totals: results[0].isEmpty ? const <String, Object?>{} : results[0].first,
      kevTotals: results[1].isEmpty ? null : results[1].first,
      cveRows: results[2],
      packageRows: results[3],
    );
  } catch (err) {
    if (!_isBadRequest(err)) rethrow;
  }
  final rows = await run(
    SrqlQueryBuilder.largeInstallWeaknesses(),
    fallback:
        'in:endpoint_vulnerability_assessments status:active '
        'sort:last_seen_at:desc limit:100',
  );
  return ScaleWeaknessSummary.fromRecords(
    rows.map(ScaleWeaknessRecord.fromJson).toList(),
  );
}

class _ScaleEventsRoute extends StatefulWidget {
  const _ScaleEventsRoute();

  @override
  State<_ScaleEventsRoute> createState() => _ScaleEventsRouteState();
}

class _ScaleEventsRouteState extends State<_ScaleEventsRoute> {
  ScaleEventTimeRange _range = ScaleEventTimeRange.last24h;

  static String _srqlTime(ScaleEventTimeRange range) => switch (range) {
    ScaleEventTimeRange.last1h => 'last_1h',
    ScaleEventTimeRange.last24h => 'last_24h',
    ScaleEventTimeRange.last7d => 'last_7d',
    ScaleEventTimeRange.last30d => 'last_30d',
  };

  @override
  Widget build(BuildContext context) {
    final time = _srqlTime(_range);
    return _ScaleRouteLoader<List<ScaleEventRecord>>(
      key: ValueKey<ScaleEventTimeRange>(_range),
      title: 'Events',
      query: SrqlQueryBuilder.largeInstallEventsGrouped(time: time),
      fallbackQuery: SrqlQueryBuilder.largeInstallEvents(time: time),
      parse: (rows) => rows.map(ScaleEventRecord.fromRow).toList(),
      builder: (_, events, now) => ScaleEventsScreen(
        events: events,
        now: now,
        initialRange: _range,
        onRangeChanged: (range) {
          if (range != _range) setState(() => _range = range);
        },
      ),
    );
  }
}

typedef _ScaleSrqlRunner = Future<List<Map<String, Object?>>> Function(
  String query, {
  String? fallback,
});

Future<List<Map<String, Object?>>> _runScaleSrql(
  WidgetRef ref,
  ActiveApiSession session,
  String query, {
  String? fallback,
}) async {
  final api = ref.read(serviceRadarApiProvider);
  Future<SrqlResult> runWithAuth(String q) => session.auth.run(
    (token) => api.runSrqlQuery(
      baseUri: session.baseUri,
      accessToken: token,
      query: q,
    ),
  );

  try {
    return (await runWithAuth(query)).results;
  } on MobileHttpException catch (err) {
    if (err.statusCode == 400 && fallback != null && fallback != query) {
      return (await runWithAuth(fallback)).results;
    }
    rethrow;
  }
}

class _ScaleRouteLoader<T> extends ConsumerStatefulWidget {
  const _ScaleRouteLoader({
    super.key,
    required this.title,
    required this.builder,
    this.query,
    this.parse,
    this.fallbackQuery,
    this.load,
  }) : assert(load != null || (query != null && parse != null));

  final String title;
  final String? query;
  final String? fallbackQuery;
  final T Function(List<Map<String, Object?>> rows)? parse;
  final Future<T> Function(_ScaleSrqlRunner run)? load;
  final Widget Function(BuildContext context, T data, DateTime now) builder;

  @override
  ConsumerState<_ScaleRouteLoader<T>> createState() =>
      _ScaleRouteLoaderState<T>();
}

class _ScaleRouteLoaderState<T> extends ConsumerState<_ScaleRouteLoader<T>> {
  Future<T>? _future;
  String? _lastInstallationId;

  void _ensureLoaded(ActiveApiSession session, {bool force = false}) {
    if (!force &&
        _lastInstallationId == session.installation.id &&
        _future != null) {
      return;
    }
    _lastInstallationId = session.installation.id;
    _future = _load(session);
  }

  Future<T> _load(ActiveApiSession session) async {
    Future<List<Map<String, Object?>>> run(String query, {String? fallback}) =>
        _runScaleSrql(ref, session, query, fallback: fallback);
    final load = widget.load;
    if (load != null) return load(run);
    final rows = await run(widget.query!, fallback: widget.fallbackQuery);
    return widget.parse!(rows);
  }

  @override
  Widget build(BuildContext context) {
    return _SessionGate(
      builder: (context, ref, session, _) {
        _ensureLoaded(session);
        final now = ref.watch(clockProvider).now();
        return FutureBuilder<T>(
          future: _future,
          builder: (context, snapshot) {
            if (snapshot.connectionState == ConnectionState.waiting &&
                !snapshot.hasData) {
              return Scaffold(
                backgroundColor: ShiftPalette.of(context).colors.canvas,
                body: Column(
                  children: <Widget>[
                    ScaleTopBar(title: widget.title),
                    Expanded(
                      child: ListView(
                        padding: const EdgeInsets.all(ShiftSpacing.side),
                        children: <Widget>[
                          ShiftSkeleton.block(height: 64),
                          const SizedBox(height: ShiftSpacing.small),
                          ShiftSkeleton.block(height: 64),
                        ],
                      ),
                    ),
                  ],
                ),
              );
            }
            if (snapshot.hasError) {
              return Scaffold(
                backgroundColor: ShiftPalette.of(context).colors.canvas,
                body: Column(
                  children: <Widget>[
                    ScaleTopBar(title: widget.title),
                    Expanded(
                      child: ShiftErrorView(
                        message:
                            'Could not load ${widget.title.toLowerCase()}.',
                        onRetry: () =>
                            setState(() => _ensureLoaded(session, force: true)),
                      ),
                    ),
                  ],
                ),
              );
            }
            return widget.builder(context, snapshot.requireData, now);
          },
        );
      },
    );
  }
}
