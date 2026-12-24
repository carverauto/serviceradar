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
    required this.accessToken,
  });

  final InstallationRecord installation;
  final Uri baseUri;
  final String accessToken;

  SrqlDevicesDataSource devicesSource(ServiceRadarApi api) =>
      SrqlDevicesDataSource(
        api: api,
        baseUri: baseUri,
        accessToken: accessToken,
      );

  SrqlTrafficDataSource trafficSource(ServiceRadarApi api) =>
      SrqlTrafficDataSource(
        api: api,
        baseUri: baseUri,
        accessToken: accessToken,
      );

  SrqlQuestionResultsDataSource questionSource(ServiceRadarApi api) =>
      SrqlQuestionResultsDataSource(
        api: api,
        baseUri: baseUri,
        accessToken: accessToken,
      );
}

/// Resolves the active server URI and bearer token (`null` when locked/signed out).
final activeApiSessionProvider = FutureProvider<ActiveApiSession?>((ref) async {
  if (ref.watch(appLockStateProvider).isLocked) return null;
  final installation = ref.watch(activeInstallationProvider);
  if (installation == null) return null;
  final baseUri = ServiceRadarApi.normalizeServerAddress(
    installation.serverAddress,
  );
  if (baseUri == null) return null;
  // Watch the store so test overrides invalidate this session cleanly.
  ref.watch(installationStoreProvider);
  final accessToken = await resolveValidAccessToken(
    ref,
    installation: installation,
    baseUri: baseUri,
  );
  if (accessToken == null || accessToken.isEmpty) return null;
  return ActiveApiSession(
    installation: installation,
    baseUri: baseUri,
    accessToken: accessToken,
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

final savedQuestionsControllerProvider = Provider<SavedQuestionsController>((
  ref,
) {
  final controller = SavedQuestionsController();
  ref.onDispose(controller.dispose);
  return controller;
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

String _routeForScaleTopic(ExploreScaleTopic topic) => switch (topic) {
  ExploreScaleTopic.requests ||
  ExploreScaleTopic.services ||
  ExploreScaleTopic.websites => AppRoutes.scaleRequests,
  ExploreScaleTopic.pathTraces => AppRoutes.scalePorts,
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
      if (ref.read(installationsProvider).isLoading) return null;
      final sessionAsync = ref.read(activeApiSessionProvider);
      if (sessionAsync.isLoading) return null;
      final hasSession = sessionAsync.value != null;
      if (!hasSession && !isPublic) return AppRoutes.connect;
      if (hasSession && loc == AppRoutes.connect) return AppRoutes.app;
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
          onAddServer: () => context.go(AppRoutes.connect),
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
            builder: (ctx, r, s, api) => DeviceDetailScreen(
              device: device,
              now: r.watch(clockProvider).now(),
              dataSource:
                  r.watch(devicesDataSourceProvider) ?? s.devicesSource(api),
              onOpenAlert: (a) =>
                  ctx.push('/alerts/${Uri.encodeComponent(a.id)}', extra: a),
            ),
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
        path: AppRoutes.dashboards,
        builder: (context, state) => _SessionGate(
          builder: (ctx, r, s, api) {
            final pinned = r.watch(homeDashboardChoiceProvider);
            return DashboardsScreen(
              api: api,
              baseUri: s.baseUri,
              accessToken: s.accessToken,
              initialFolder: state.uri.queryParameters['folder'],
              pinnedHomeDashboardId: pinned?.id,
              onPinHome: (detail) => _pinDashboard(r, detail, 'authored'),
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
                accessToken: s.accessToken,
                dashboardId: id,
                dashboardType: type,
                folder: state.uri.queryParameters['folder'],
                initialTitle: state.uri.queryParameters['title'],
                isPinnedHome: pinned?.id == id && pinned?.type == type,
                onPinHome: (detail) => _pinDashboard(r, detail, type),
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
          builder: (_, items, now) =>
              ScaleAnomaliesScreen(anomalies: items, now: now),
        ),
      ),
      GoRoute(
        path: AppRoutes.scaleBgp,
        builder: (context, state) => _ScaleRouteLoader<List<ScaleBgpPeer>>(
          title: 'BGP peers',
          query: SrqlQueryBuilder.largeInstallBgpPeers(),
          fallbackQuery: 'in:bmp_events time:last_7d sort:time:desc limit:100',
          parse: (rows) => rows
              .map((r) => ScaleBgpPeer(session: BgpPeerSession.fromJson(r)))
              .toList(),
          builder: (_, peers, now) => ScaleBgpScreen(peers: peers, now: now),
        ),
      ),
      GoRoute(
        path: AppRoutes.scaleEvents,
        builder: (context, state) => _ScaleRouteLoader<List<ScaleEventRecord>>(
          title: 'Events',
          query: SrqlQueryBuilder.largeInstallEvents(),
          fallbackQuery: 'in:events sort:time:desc limit:100',
          parse: (rows) => rows
              .map(
                (r) => ScaleEventRecord(
                  event: NetworkEvent.fromJson(r),
                  severityId: asInt(r['severity_id']) ?? 0,
                ),
              )
              .toList(),
          builder: (_, events, now) =>
              ScaleEventsScreen(events: events, now: now),
        ),
      ),
      GoRoute(
        path: AppRoutes.scalePorts,
        builder: (context, state) => _ScaleRouteLoader<List<ScalePortRecord>>(
          title: 'Ports that matter',
          query: SrqlQueryBuilder.largeInstallPortsDown(),
          fallbackQuery:
              'in:interfaces if_admin_status:1 if_oper_status:2 limit:100',
          parse: (rows) => rows
              .map(
                (r) => ScalePortRecord(
                  port: PortThatMatters.fromJson(r),
                  ifIndex: asInt(r['if_index']) ?? 0,
                ),
              )
              .toList(),
          builder: (_, ports, _) => ScalePortsScreen(ports: ports),
        ),
      ),
      GoRoute(
        path: AppRoutes.scaleRequests,
        builder: (context, state) => _ScaleRouteLoader<List<ScaleServiceStat>>(
          title: 'Requests',
          query: 'in:otel_trace_summaries time:last_1h sort:timestamp:desc limit:100',
          fallbackQuery:
              'in:otel_traces time:last_1h sort:timestamp:desc limit:100',
          parse: (rows) => ScaleServiceStat.aggregateTraces(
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
          ),
          builder: (_, services, _) => ScaleRequestsScreen(services: services),
        ),
      ),
      GoRoute(
        path: AppRoutes.scaleWeaknesses,
        builder: (context, state) =>
            _ScaleRouteLoader<List<ScaleWeaknessRecord>>(
              title: 'Weaknesses',
              query: SrqlQueryBuilder.largeInstallWeaknesses(),
              fallbackQuery:
                  'in:endpoint_vulnerability_assessments status:active '
                  'sort:last_seen_at:desc limit:100',
              parse: (rows) => rows
                  .map(
                    (r) => ScaleWeaknessRecord(
                      assessment: VulnerabilityAssessment.fromJson(r),
                      exploitAvailable: asBool(r['exploit_available']) ?? false,
                      packageName: asString(r['package_name']),
                      fixedVersion: asString(r['fixed_version']),
                      deviceName: asString(r['device_hostname']),
                    ),
                  )
                  .toList(),
              builder: (_, items, _) => ScaleWeaknessesScreen(
                assessments: items,
                starRocksAvailable: !_flowsMissingStarRocks(
                  ref.read(bootstrapProvider).value,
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
            bearerToken: s.accessToken,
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
    final session = ref.watch(activeApiSessionProvider).value;
    if (session == null) {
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
                  'level': QuestionCondition(values: <String>['errors']),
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
          exploreBuilder: (_) => ExploreScreen(
            bootstrap: bootstrap,
            api: api,
            baseUri: session.baseUri,
            accessToken: session.accessToken,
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

class _ScaleRouteLoader<T> extends ConsumerStatefulWidget {
  const _ScaleRouteLoader({
    required this.title,
    required this.query,
    required this.parse,
    required this.builder,
    this.fallbackQuery,
  });

  final String title;
  final String query;
  final String? fallbackQuery;
  final T Function(List<Map<String, Object?>> rows) parse;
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
    final api = ref.read(serviceRadarApiProvider);
    _future = _loadWithFallback(api, session);
  }

  Future<T> _loadWithFallback(
    ServiceRadarApi api,
    ActiveApiSession session,
  ) async {
    var token = session.accessToken;
    Future<SrqlResult> runWithAuth(String query) async {
      try {
        return await api.runSrqlQuery(
          baseUri: session.baseUri,
          accessToken: token,
          query: query,
        );
      } on MobileHttpException catch (err) {
        if (err.statusCode != 401) rethrow;
        final refreshed = await ref
            .read(authTokenResolverProvider)
            .resolve(
              installation: session.installation,
              baseUri: session.baseUri,
              forceRefresh: true,
            );
        if (refreshed == null || refreshed == token) rethrow;
        token = refreshed;
        return api.runSrqlQuery(
          baseUri: session.baseUri,
          accessToken: token,
          query: query,
        );
      }
    }

    try {
      final res = await runWithAuth(widget.query);
      return widget.parse(res.results);
    } on MobileHttpException catch (err) {
      final fallback = widget.fallbackQuery;
      if (err.statusCode == 400 &&
          fallback != null &&
          fallback != widget.query) {
        final res = await runWithAuth(fallback);
        return widget.parse(res.results);
      }
      rethrow;
    }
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
