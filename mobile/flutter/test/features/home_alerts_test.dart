import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/app_shell.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/app/unack_alert_bar.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/features/alerts/alert_detail_screen.dart';
import 'package:serviceradar_mobile/features/alerts/alerts_screen.dart';
import 'package:serviceradar_mobile/features/auth/app_lock_screen.dart';
import 'package:serviceradar_mobile/features/auth/settings_screen.dart';
import 'package:serviceradar_mobile/features/home/home_dashboard_switcher.dart';
import 'package:serviceradar_mobile/features/home/home_screen.dart';
import 'package:serviceradar_mobile/features/home/home_state_model.dart';
import 'package:serviceradar_mobile/features/home/one_day_lanes.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';
import 'package:serviceradar_mobile/widgets/shift_state_field.dart';
import 'package:serviceradar_mobile/widgets/shift_states.dart';

class _FixedClock implements Clock {
  _FixedClock(this.value);
  DateTime value;
  @override
  DateTime now() => value;
}

class _FakeDeviceAuth implements DeviceAuthProvider {
  _FakeDeviceAuth();
  @override
  Future<bool> authenticate({required String reason}) async => true;
}

class _FakeHttpClient implements MobileHttpClient {
  _FakeHttpClient(this._handler);
  final MobileHttpResponse Function(MobileHttpRequest request) _handler;
  final List<MobileHttpRequest> requests = [];

  @override
  Future<MobileHttpResponse> send(MobileHttpRequest request) async {
    requests.add(request);
    return _handler(request);
  }

  @override
  void close() {}
}

class _AsyncHttpClient implements MobileHttpClient {
  _AsyncHttpClient(this._handler);
  final Future<MobileHttpResponse> Function(MobileHttpRequest request) _handler;
  final List<MobileHttpRequest> requests = [];

  @override
  Future<MobileHttpResponse> send(MobileHttpRequest request) {
    requests.add(request);
    return _handler(request);
  }

  @override
  void close() {}
}

class _FetchOnMount extends ConsumerStatefulWidget {
  const _FetchOnMount();

  @override
  ConsumerState<_FetchOnMount> createState() => _FetchOnMountState();
}

class _FetchOnMountState extends ConsumerState<_FetchOnMount> {
  @override
  void initState() {
    super.initState();
    unawaited(
      ref
          .read(serviceRadarApiProvider)
          .discover(Uri.parse('https://host01.example.com')),
    );
  }

  @override
  Widget build(BuildContext context) => const Text('Private Content');
}

class _SeededAlertsController extends AlertsController {
  _SeededAlertsController(this._initial);
  final AlertsState _initial;
  @override
  AlertsState build() {
    ref.onDispose(cancelBatchAckTimer);
    return _initial;
  }
}

class _SeededHomeDataController extends HomeDataController {
  _SeededHomeDataController(this._initial);
  final HomeDataState _initial;
  @override
  HomeDataState build() => _initial;
}

class _SeededBootstrap extends BootstrapNotifier {
  _SeededBootstrap(this._info);
  final BootstrapInfo? _info;
  @override
  Future<BootstrapInfo?> build() async => _info;
}

class _SeededInstallations extends InstallationsNotifier {
  _SeededInstallations(this._state);
  final InstallationsState _state;
  @override
  Future<InstallationsState> build() async => _state;
}

String _requestSrqlQuery(MobileHttpRequest request) {
  final bytes = request.body;
  if (bytes == null || bytes.isEmpty) return '';
  final body = jsonDecode(utf8.decode(bytes)) as Map<String, Object?>;
  return (body['query'] as String?) ?? '';
}

MobileHttpResponse _jsonResponse(
  int statusCode,
  Object body, {
  Map<String, String> headers = const {},
}) {
  return MobileHttpResponse(
    statusCode: statusCode,
    headers: {'content-type': 'application/json', ...headers},
    bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(body))),
  );
}

AlertRecord _syntheticAlert({
  required String id,
  String title = 'Link down on core-sw-1',
  AlertSeverity severity = AlertSeverity.critical,
  AlertStatus status = AlertStatus.pending,
  String? deviceUid = 'dev-core-1',
  required DateTime triggeredAt,
  DateTime? acknowledgedAt,
  DateTime? snoozeUntil,
  Map<String, String> metadata = const {},
}) {
  return AlertRecord(
    id: id,
    title: title,
    severity: severity,
    status: status,
    deviceUid: deviceUid,
    triggeredAt: triggeredAt,
    acknowledgedAt: acknowledgedAt,
    snoozeUntil: snoozeUntil,
    metadata: metadata,
  );
}

Widget _wrapApp(
  Widget child, {
  List<dynamic> overrides = const [],
  TargetPlatform platform = TargetPlatform.iOS,
  Size size = const Size(390, 844),
  Brightness brightness = Brightness.light,
}) {
  return ProviderScope(
    overrides: overrides.cast(),
    child: MaterialApp(
      key: ValueKey<String>(
        '${platform.name}_${brightness.name}_${size.width}',
      ),
      theme: buildShiftTheme(brightness, platform),
      home: MediaQuery(
        data: MediaQueryData(size: size, disableAnimations: true),
        child: child,
      ),
    ),
  );
}

Future<InstallationStore> _seedStore(InstallationRecord record) async {
  final kv = InMemoryKeyValueStore();
  final store = InstallationStore(kv);
  await store.upsertInstallation(
    id: record.id,
    serverAddress: record.serverAddress,
    displayName: record.displayName,
  );
  await store.saveTokens(
    record.id,
    const StoredTokens(accessToken: 'tok-synthetic'),
  );
  return store;
}

void _noop() {}

void main() {
  final baseNow = DateTime.utc(2026, 6, 15, 14, 0);
  const testInstallation = InstallationRecord(
    id: 'inst-synthetic-1',
    serverAddress: 'https://radar.example',
    displayName: 'Example Lab',
  );

  group('Home state priority (owner decision A7)', () {
    test('unacked critical alert within 24h produces critical red field', () {
      final alert = _syntheticAlert(
        id: 'a-1',
        triggeredAt: baseNow.subtract(const Duration(hours: 2)),
      );
      final verdict = computeHomeState(
        alerts: [alert],
        counts: const HomeCounts(devicesTotal: 12, devicesOnline: 12),
        now: baseNow,
        lastUpdatedAt: baseNow.subtract(const Duration(minutes: 1)),
      );
      expect(verdict.kind, HomeVerdictKind.critical);
      expect(verdict.fieldState, ShiftFieldState.critical);
      expect(verdict.primaryActionLabel, 'Acknowledge');
      expect(verdict.secondaryActionLabel, 'Open');
    });

    test('critical alert older than 24h does NOT keep Home red', () {
      final oldAlert = _syntheticAlert(
        id: 'a-old',
        severity: AlertSeverity.critical,
        status: AlertStatus.pending,
        triggeredAt: baseNow.subtract(const Duration(hours: 25)),
      );
      final verdict = computeHomeState(
        alerts: [oldAlert],
        counts: const HomeCounts(devicesTotal: 12, devicesOnline: 12),
        now: baseNow,
        lastUpdatedAt: baseNow.subtract(const Duration(minutes: 1)),
      );
      expect(verdict.kind, isNot(HomeVerdictKind.critical));
      expect(verdict.fieldState, isNot(ShiftFieldState.critical));
      expect(verdict.kind, HomeVerdictKind.warning);
      expect(verdict.fieldState, ShiftFieldState.warning);
    });

    test('acknowledged critical alert within 24h produces criticalAck', () {
      final acked = _syntheticAlert(
        id: 'a-ack',
        status: AlertStatus.acknowledged,
        triggeredAt: baseNow.subtract(const Duration(hours: 3)),
        acknowledgedAt: baseNow.subtract(const Duration(minutes: 20)),
      );
      final verdict = computeHomeState(
        alerts: [acked],
        counts: const HomeCounts(devicesTotal: 12, devicesOnline: 12),
        now: baseNow,
        lastUpdatedAt: baseNow.subtract(const Duration(minutes: 1)),
      );
      expect(verdict.kind, HomeVerdictKind.criticalAck);
      expect(verdict.fieldState, ShiftFieldState.criticalAck);
      expect(verdict.primaryActionLabel, 'Open');
      expect(verdict.secondaryActionLabel, 'Snooze');
    });

    test('warning alert produces warning canvas + amber edge', () {
      final warn = _syntheticAlert(
        id: 'a-warn',
        severity: AlertSeverity.warning,
        triggeredAt: baseNow.subtract(const Duration(hours: 1)),
      );
      final verdict = computeHomeState(
        alerts: [warn],
        counts: const HomeCounts(devicesTotal: 12, devicesOnline: 12),
        now: baseNow,
        lastUpdatedAt: baseNow.subtract(const Duration(minutes: 1)),
      );
      expect(verdict.kind, HomeVerdictKind.warning);
      expect(verdict.fieldState, ShiftFieldState.warning);
    });

    test('offline camera headline agrees in number with the count', () {
      String headlineFor(int camerasOnline) => computeHomeState(
        alerts: const [],
        counts: HomeCounts(
          devicesTotal: 12,
          devicesOnline: 12,
          camerasTotal: 3,
          camerasOnline: camerasOnline,
        ),
        now: baseNow,
        lastUpdatedAt: baseNow.subtract(const Duration(minutes: 1)),
      ).headline;

      expect(headlineFor(2), '1 camera offline');
      expect(headlineFor(0), '3 cameras offline');
    });

    test('all healthy fresh state produces calm green field', () {
      final verdict = computeHomeState(
        alerts: const [],
        counts: const HomeCounts(
          devicesTotal: 12,
          devicesOnline: 12,
          camerasTotal: 3,
          camerasOnline: 3,
          servicesTotal: 5,
          servicesUp: 5,
        ),
        now: baseNow,
        lastUpdatedAt: baseNow.subtract(const Duration(minutes: 2)),
      );
      expect(verdict.kind, HomeVerdictKind.calm);
      expect(verdict.fieldState, ShiftFieldState.calm);
    });

    test('calm field does not claim "No open alerts" while some are open', () {
      final verdict = computeHomeState(
        alerts: [
          _syntheticAlert(
            id: 'info-1',
            severity: AlertSeverity.info,
            triggeredAt: baseNow.subtract(const Duration(hours: 1)),
          ),
          _syntheticAlert(
            id: 'snoozed-1',
            triggeredAt: baseNow.subtract(const Duration(hours: 1)),
            snoozeUntil: baseNow.add(const Duration(hours: 1)),
          ),
        ],
        counts: const HomeCounts(devicesTotal: 12, devicesOnline: 12),
        now: baseNow,
        lastUpdatedAt: baseNow.subtract(const Duration(minutes: 2)),
      );
      expect(verdict.kind, HomeVerdictKind.calm);
      expect(verdict.subtitle, '2 open alerts, none urgent.');

      final empty = computeHomeState(
        alerts: const [],
        counts: const HomeCounts(devicesTotal: 12, devicesOnline: 12),
        now: baseNow,
        lastUpdatedAt: baseNow.subtract(const Duration(minutes: 2)),
      );
      expect(empty.subtitle, 'No open alerts.');
    });

    test('stale (>10 min) and offline are hatched stale, NEVER green', () {
      final stale = computeHomeState(
        alerts: const [],
        counts: const HomeCounts(devicesTotal: 12, devicesOnline: 12),
        now: baseNow,
        lastUpdatedAt: baseNow.subtract(const Duration(minutes: 12)),
      );
      expect(stale.kind, HomeVerdictKind.stale);
      expect(stale.fieldState, ShiftFieldState.stale);
      expect(stale.fieldState, isNot(ShiftFieldState.calm));

      final offline = computeHomeState(
        alerts: const [],
        counts: const HomeCounts(devicesTotal: 12, devicesOnline: 12),
        now: baseNow,
        lastUpdatedAt: baseNow.subtract(const Duration(minutes: 1)),
        isOffline: true,
      );
      expect(offline.kind, HomeVerdictKind.stale);
      expect(offline.fieldState, ShiftFieldState.stale);
      expect(offline.fieldState, isNot(ShiftFieldState.calm));
    });

    test('server error or cold load is never calm green', () {
      const healthy = HomeCounts(devicesTotal: 12, devicesOnline: 12);
      final failed = computeHomeState(
        alerts: const [],
        counts: healthy,
        now: baseNow,
        lastUpdatedAt: baseNow.subtract(const Duration(minutes: 2)),
        error: 'The server returned an error (HTTP 503).',
      );
      expect(failed.kind, HomeVerdictKind.stale);
      expect(failed.fieldState, isNot(ShiftFieldState.calm));
      expect(failed.headline, isNot('All reachable'));

      final coldLoad = computeHomeState(
        alerts: const [],
        counts: const HomeCounts(),
        now: baseNow,
      );
      expect(coldLoad.kind, HomeVerdictKind.stale);
      expect(coldLoad.fieldState, isNot(ShiftFieldState.calm));
      expect(coldLoad.subtitle, isNot('No open alerts.'));

      final critical = computeHomeState(
        alerts: [
          _syntheticAlert(
            id: 'a-err-crit',
            triggeredAt: baseNow.subtract(const Duration(minutes: 5)),
          ),
        ],
        counts: healthy,
        now: baseNow,
        error: 'The server returned an error (HTTP 500).',
      );
      expect(critical.kind, HomeVerdictKind.critical);
    });

    test('no devices or alerts permission produces Guard view', () {
      final verdict = computeHomeState(
        alerts: const [],
        counts: const HomeCounts(),
        now: baseNow,
        canViewDevices: false,
        canViewAlerts: false,
      );
      expect(verdict.kind, HomeVerdictKind.guard);
      expect(verdict.isGuard, isTrue);
    });
  });

  group('HomeScreen widget', () {
    testWidgets('omits alert banners and critical alert hero on Home', (
      tester,
    ) async {
      const notice = '1 of 2 acknowledged. 1 could not be updated.';
      final crit = _syntheticAlert(
        id: 'a-crit-1',
        title: 'Uplink lost on edge-gw-1',
        triggeredAt: baseNow.subtract(const Duration(minutes: 30)),
      );
      await tester.pumpWidget(
        _wrapApp(
          const HomeScreen(),
          size: const Size(390, 844),
          overrides: [
            clockProvider.overrideWithValue(_FixedClock(baseNow)),
            alertsControllerProvider.overrideWith(
              () => _SeededAlertsController(
                AlertsState(alerts: [crit], notice: notice),
              ),
            ),
            homeDataControllerProvider.overrideWith(
              () => _SeededHomeDataController(
                HomeDataState(
                  counts: const HomeCounts(
                    devicesTotal: 12,
                    devicesOnline: 11,
                    devicesOffline: 1,
                    camerasTotal: 3,
                    camerasOnline: 3,
                    servicesTotal: 5,
                    servicesUp: 5,
                    requestsTotal: 420,
                    requestsFailed: 2,
                    riskHighCount: 1,
                    eventsLast12h: 4,
                  ),
                  lastUpdatedAt: baseNow.subtract(const Duration(minutes: 1)),
                  laneSeries: const [
                    OneDayLaneData(
                      label: 'Alerts',
                      summary: '1 critical',
                      segments: [
                        LaneSegmentStatus.ok,
                        LaneSegmentStatus.ok,
                        LaneSegmentStatus.critical,
                      ],
                    ),
                    OneDayLaneData(
                      label: 'Outages',
                      summary: '1 offline',
                      segments: [
                        LaneSegmentStatus.ok,
                        LaneSegmentStatus.warning,
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      );

      expect(
        find.byKey(const ValueKey<String>('home_top_bar')),
        findsOneWidget,
      );
      expect(find.text('Overview'), findsOneWidget);
      expect(find.text('affected first'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('home_alerts_notice_banner')),
        findsNothing,
      );
      expect(find.text(notice), findsNothing);
      expect(
        find.byKey(const ValueKey<String>('home_primary_ack_button')),
        findsNothing,
      );
      expect(find.text('Critical alert'), findsNothing);
      expect(find.text('Uplink lost on edge-gw-1'), findsNothing);
      expect(
        find.byKey(const ValueKey<String>('one_day_lane_alerts')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('one_day_lane_outages')),
        findsOneWidget,
      );
    });

    testWidgets(
      'pinned dashboard replaces the Overview content below the state header',
      (tester) async {
        final built = <String>[];
        await tester.pumpWidget(
          _wrapApp(
            HomeScreen(
              pinnedDashboardBuilder: (choice) {
                built.add('${choice.type}/${choice.id}');
                return Text('Panels of ${choice.title}');
              },
            ),
            size: const Size(390, 900),
            overrides: [
              clockProvider.overrideWithValue(_FixedClock(baseNow)),
              homeDashboardChoiceProvider.overrideWithValue(
                const HomeDashboardChoice(
                  id: 'dash-9',
                  type: 'authored',
                  title: 'Edge health',
                ),
              ),
              alertsControllerProvider.overrideWith(
                () => _SeededAlertsController(const AlertsState(alerts: [])),
              ),
              homeDataControllerProvider.overrideWith(
                () => _SeededHomeDataController(
                  HomeDataState(
                    counts: const HomeCounts(
                      devicesTotal: 24,
                      devicesOnline: 24,
                      eventsLast12h: 3,
                    ),
                    lastUpdatedAt: baseNow.subtract(const Duration(minutes: 1)),
                    laneSeries: const [
                      OneDayLaneData(
                        label: 'Alerts',
                        summary: 'none',
                        segments: [LaneSegmentStatus.ok],
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
        await tester.pump();

        expect(built, contains('authored/dash-9'));
        expect(find.text('Panels of Edge health'), findsOneWidget);
        expect(find.byType(OneDayLanes), findsNothing);
        expect(find.text('Last 12 hours'), findsNothing);
        expect(find.text('Home opens with Edge health'), findsOneWidget);
      },
    );

    testWidgets(
      'renders traffic area band and routes every Home tile and lane directly',
      (tester) async {
        tester.view.physicalSize = const Size(390, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final calls = <String>[];
        await tester.pumpWidget(
          _wrapApp(
            HomeScreen(
              onOpenAlertsTab: () => calls.add('alerts'),
              onOpenDevicesTab: () => calls.add('devices'),
              onOpenCamerasTab: () => calls.add('cameras'),
              onOpenExploreTab: () => calls.add('explore'),
              onOpenTraffic: () => calls.add('traffic'),
              onOpenLogs: () => calls.add('logs'),
              onOpenEvents: () => calls.add('events'),
              onOpenRequests: () => calls.add('requests'),
              onOpenWeaknesses: () => calls.add('weaknesses'),
              onOpenServices: () => calls.add('services'),
            ),
            size: const Size(390, 900),
            overrides: [
              clockProvider.overrideWithValue(_FixedClock(baseNow)),
              alertsControllerProvider.overrideWith(
                () => _SeededAlertsController(const AlertsState(alerts: [])),
              ),
              homeDataControllerProvider.overrideWith(
                () => _SeededHomeDataController(
                  HomeDataState(
                    counts: const HomeCounts(
                      devicesTotal: 24,
                      devicesOnline: 24,
                      camerasTotal: 4,
                      camerasOnline: 4,
                      servicesTotal: 8,
                      servicesUp: 8,
                      requestsTotal: 1000,
                      requestsFailed: 3,
                      riskHighCount: 2,
                      eventsLast12h: 19,
                    ),
                    lastUpdatedAt: baseNow.subtract(const Duration(minutes: 1)),
                    traffic: const HomeTrafficSummary(
                      headline: 'Reported traffic at 14:00',
                      value: '8.71',
                      unit: 'Gbit/s',
                      points: [4e9, 5e9, 6e9, 8.71e9],
                      topSenderLabel: '198.51.100.12, 24%',
                      referenceLabel: '5 Gbit/s',
                    ),
                    laneSeries: const [
                      OneDayLaneData(
                        label: 'Outages',
                        summary: 'None',
                        segments: [LaneSegmentStatus.ok, LaneSegmentStatus.ok],
                      ),
                      OneDayLaneData(
                        label: 'Alerts',
                        summary: '2 raised',
                        segments: [
                          LaneSegmentStatus.ok,
                          LaneSegmentStatus.warning,
                        ],
                      ),
                      OneDayLaneData(
                        label: 'Log errors',
                        summary: '9 in 24h',
                        segments: [
                          LaneSegmentStatus.ok,
                          LaneSegmentStatus.warning,
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );

        expect(find.text('Overview'), findsOneWidget);
        expect(find.text('Reported traffic at 14:00'), findsOneWidget);
        expect(find.text('198.51.100.12, 24%'), findsOneWidget);
        expect(find.text('5 Gbit/s'), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('one_day_lane_alerts')),
          findsNothing,
        );

        await tester.tap(
          find.byKey(const ValueKey<String>('one_day_lanes_traffic_band')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('one_day_lane_outages')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('one_day_lane_log_errors')),
        );
        await tester.tap(find.text('Services'));
        await tester.tap(find.text('Requests'));
        await tester.tap(find.text('Risk'));
        await tester.tap(find.text('Events'));

        expect(calls, [
          'traffic',
          'devices',
          'logs',
          'services',
          'requests',
          'weaknesses',
          'events',
        ]);
      },
    );

    test('HomeDataController parses flexible flow columns and omits duplicate traffic lane', () async {
      final store = await _seedStore(testInstallation);
      final bucket1 = baseNow
          .subtract(const Duration(hours: 2))
          .toIso8601String();
      final bucket2 = baseNow
          .subtract(const Duration(hours: 1))
          .toIso8601String();
      // 3.92e12 bytes/h * 8 / 3600 = 8.711... Gbit/s
      const bytesLastHour = 3920000000000;
      final client = _FakeHttpClient((request) {
        final query = _requestSrqlQuery(request);
        if (query.startsWith('in:flows') && query.contains('bucket:1h')) {
          return _jsonResponse(200, {
            'results': [
              {'bucket': bucket1, 'sum': 2000000000000},
              {'bucket': bucket2, 'bytes_total': bytesLastHour},
            ],
          });
        }
        if (query.startsWith('in:flows') &&
            query.contains('by src_endpoint_ip')) {
          return _jsonResponse(500, {'error': 'temporary_failure'});
        }
        if (query.startsWith('in:flows')) {
          return _jsonResponse(200, {
            'results': [
              {'total_bytes': bytesLastHour},
            ],
          });
        }
        if (query.startsWith('in:devices') && query.contains('availability')) {
          return _jsonResponse(200, {
            'results': [
              {'availability': 'available', 'devices': 10},
            ],
          });
        }
        return _jsonResponse(200, {'results': []});
      });

      final container = ProviderContainer(
        overrides: [
          clockProvider.overrideWithValue(_FixedClock(baseNow)),
          installationStoreProvider.overrideWithValue(store),
          mobileHttpClientProvider.overrideWithValue(client),
          installationsProvider.overrideWith(
            () => _SeededInstallations(
              const InstallationsState(
                installations: [testInstallation],
                activeId: 'inst-synthetic-1',
              ),
            ),
          ),
          bootstrapProvider.overrideWith(() => _SeededBootstrap(null)),
        ],
      );
      addTearDown(container.dispose);
      await container.read(installationsProvider.future);
      await container.read(homeDataControllerProvider.notifier).refresh();

      final state = container.read(homeDataControllerProvider);
      expect(state.traffic, isNotNull);
      expect(state.traffic!.points.length, 24);
      expect(state.traffic!.value, '8.71');
      expect(state.traffic!.unit, 'Gbit/s');
      expect(state.traffic!.referenceLabel, '5 Gbit/s');
      expect(state.traffic!.topSenderLabel, isNull);
      expect(
        state.laneSeries.any((l) => l.label == 'Reported traffic'),
        isFalse,
      );
    });

    test('HomeDataController skips flow queries when bootstrap marks flows starrocks_required', () async {
      final store = await _seedStore(testInstallation);
      final client = _FakeHttpClient((request) {
        final query = _requestSrqlQuery(request);
        if (query.startsWith('in:devices')) {
          return _jsonResponse(200, {
            'results': [
              {'availability': 'available', 'devices': 5},
            ],
          });
        }
        return _jsonResponse(200, {'results': []});
      });
      const bootstrap = BootstrapInfo(
        apiLevel: 1,
        user: MobileUser(
          id: 'u-1',
          displayName: 'Alex Operator',
          email: 'alex@example.test',
          role: 'admin',
        ),
        permissions: {'devices.read'},
        features: {
          'flows': FeatureStatus(
            id: MobileFeatureId.flows,
            rawId: 'flows',
            available: false,
            reason: FeatureUnavailableReason.starrocksRequired,
          ),
        },
      );

      final container = ProviderContainer(
        overrides: [
          clockProvider.overrideWithValue(_FixedClock(baseNow)),
          installationStoreProvider.overrideWithValue(store),
          mobileHttpClientProvider.overrideWithValue(client),
          installationsProvider.overrideWith(
            () => _SeededInstallations(
              const InstallationsState(
                installations: [testInstallation],
                activeId: 'inst-synthetic-1',
              ),
            ),
          ),
          bootstrapProvider.overrideWith(() => _SeededBootstrap(bootstrap)),
        ],
      );
      addTearDown(container.dispose);
      await container.read(installationsProvider.future);
      await container.read(bootstrapProvider.future);
      await container.read(homeDataControllerProvider.notifier).refresh();

      final flowQueries = client.requests.where(
        (r) => _requestSrqlQuery(r).startsWith('in:flows'),
      );
      expect(flowQueries, isEmpty);
      expect(container.read(homeDataControllerProvider).traffic, isNull);
    });

    test('HomeDataController reads CNPG scalar counts for stale devices and events', () async {
      final store = await _seedStore(testInstallation);
      final client = _FakeHttpClient((request) {
        final query = _requestSrqlQuery(request);
        if (query.startsWith('in:devices availability:unavailable') &&
            query.contains('availability_changed_at:<')) {
          return _jsonResponse(200, {
            'results': [40],
            'schema': {
              'columns': ['devices'],
            },
          });
        }
        if (query == 'in:events time:last_12h stats:"count() as total"') {
          return _jsonResponse(200, {
            'results': [42],
            'schema': {
              'columns': ['count'],
            },
          });
        }
        if (query.startsWith('in:devices') &&
            query.contains('by availability')) {
          return _jsonResponse(200, {
            'results': [
              {'availability': 'available', 'devices': 50},
              {'availability': 'unavailable', 'devices': 40},
            ],
          });
        }
        return _jsonResponse(200, {'results': []});
      });

      final container = ProviderContainer(
        overrides: [
          clockProvider.overrideWithValue(_FixedClock(baseNow)),
          installationStoreProvider.overrideWithValue(store),
          mobileHttpClientProvider.overrideWithValue(client),
          installationsProvider.overrideWith(
            () => _SeededInstallations(
              const InstallationsState(
                installations: [testInstallation],
                activeId: 'inst-synthetic-1',
              ),
            ),
          ),
          bootstrapProvider.overrideWith(() => _SeededBootstrap(null)),
        ],
      );
      addTearDown(container.dispose);
      await container.read(installationsProvider.future);
      await container.read(homeDataControllerProvider.notifier).refresh();

      final counts = container.read(homeDataControllerProvider).counts;
      expect(counts.devicesOnline, 50);
      expect(counts.devicesOffline, 0);
      expect(counts.devicesTotal, 50);
      expect(counts.eventsLast12h, 42);
    });

    testWidgets(
      'Guard view shown when user lacks devices & alerts permission',
      (tester) async {
        await tester.pumpWidget(
          _wrapApp(
            const HomeScreen(canViewDevices: false, canViewAlerts: false),
            overrides: [clockProvider.overrideWithValue(_FixedClock(baseNow))],
          ),
        );
        expect(
          find.byKey(const ValueKey<String>('home_guard_view')),
          findsOneWidget,
        );
        expect(find.text('Limited access'), findsOneWidget);
      },
    );

    testWidgets(
      'renders vertical timeline rail, footer row, and sticky header on scroll',
      (tester) async {
        final store = await _seedStore(testInstallation);
        final client = _FakeHttpClient((request) {
          if (request.uri.path.contains('/api/mobile/v1/dashboards')) {
            return _jsonResponse(200, {
              'breadcrumbs': [],
              'folders': [],
              'favorites': [],
              'templates': [],
              'dashboards': [
                {
                  'id': 'dash-ops-1',
                  'type': 'authored',
                  'title': 'Operations',
                  'description': 'Synthetic operations board',
                  'favorite': false,
                  'template': false,
                  'native': false,
                  'path': [],
                },
                {
                  'id': 'dash-net-1',
                  'type': 'authored',
                  'title': 'Network links',
                  'favorite': true,
                  'template': false,
                  'native': false,
                  'path': [
                    {'id': 'f-net', 'title': 'Network'},
                  ],
                },
              ],
            });
          }
          return _jsonResponse(200, {'results': [], 'pagination': {}});
        });

        await tester.pumpWidget(
          _wrapApp(
            const HomeScreen(onOpenExploreTab: _noop),
            size: const Size(390, 640),
            overrides: [
              clockProvider.overrideWithValue(_FixedClock(baseNow)),
              installationStoreProvider.overrideWithValue(store),
              mobileHttpClientProvider.overrideWithValue(client),
              installationsProvider.overrideWith(
                () => _SeededInstallations(
                  const InstallationsState(
                    installations: [testInstallation],
                    activeId: 'inst-synthetic-1',
                  ),
                ),
              ),
              alertsControllerProvider.overrideWith(
                () => _SeededAlertsController(const AlertsState(alerts: [])),
              ),
              homeDataControllerProvider.overrideWith(
                () => _SeededHomeDataController(
                  HomeDataState(
                    counts: const HomeCounts(
                      devicesTotal: 16,
                      devicesOnline: 16,
                      camerasTotal: 2,
                      camerasOnline: 2,
                      servicesTotal: 4,
                      servicesUp: 4,
                      eventsLast12h: 3,
                    ),
                    lastUpdatedAt: baseNow.subtract(const Duration(minutes: 1)),
                    recentEvents: [
                      HomeEventItem(
                        id: 'ev-1',
                        title: 'Branch router recovered',
                        source: 'Synthetic site A',
                        timestamp: baseNow.subtract(const Duration(hours: 1)),
                      ),
                      HomeEventItem(
                        id: 'ev-2',
                        title: 'Database disk at 62%',
                        source: 'Synthetic site B',
                        severity: AlertSeverity.warning,
                        timestamp: baseNow.subtract(const Duration(hours: 3)),
                      ),
                      HomeEventItem(
                        id: 'ev-3',
                        title: 'Backup completed',
                        source: 'Scheduled job',
                        timestamp: baseNow.subtract(const Duration(hours: 5)),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );

        // At top, compact sticky header is absent from the tree.
        expect(
          find.byKey(const ValueKey<String>('home_compact_sticky_header')),
          findsNothing,
        );

        // Scroll past the top state header to trigger compact sticky header
        // and reveal the timeline rail + footer row.
        final listView = find.byType(ListView).first;
        await tester.scrollUntilVisible(
          find.byKey(const ValueKey<String>('home_dashboard_footer_row')),
          160,
          scrollable: find
              .descendant(of: listView, matching: find.byType(Scrollable))
              .first,
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey<String>('home_compact_sticky_header')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('home_timeline_rail')),
          findsOneWidget,
        );
        expect(find.text('Branch router recovered'), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('home_dashboard_footer_row')),
          findsOneWidget,
        );
        expect(find.text('Home opens with Overview'), findsOneWidget);
        expect(find.text('Choose another dashboard'), findsOneWidget);

        // Tapping the footer row opens the Shift Dashboards switcher sheet.
        await tester.tap(
          find.byKey(const ValueKey<String>('home_dashboard_footer_row')),
        );
        await tester.pumpAndSettle();

        expect(find.text('Dashboards'), findsOneWidget);
        expect(find.text('Find a dashboard'), findsOneWidget);
        expect(find.text('Built in'), findsOneWidget);
        expect(find.text('Operations'), findsOneWidget);
        expect(find.text('Network links'), findsOneWidget);
        expect(find.text('In Network'), findsOneWidget);
        expect(find.text('All 3 dashboards'), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('dashboard_home_callout')),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'Last 12 hours events open full-page EventDetailScreen with actions',
      (tester) async {
        final openedDevices = <String>[];
        var openedAllEvents = 0;

        await tester.pumpWidget(
          _wrapApp(
            HomeScreen(
              onOpenEventDevice: openedDevices.add,
              onOpenEvents: () => openedAllEvents++,
            ),
            size: const Size(390, 900),
            overrides: [
              clockProvider.overrideWithValue(_FixedClock(baseNow)),
              alertsControllerProvider.overrideWith(
                () => _SeededAlertsController(const AlertsState(alerts: [])),
              ),
              homeDataControllerProvider.overrideWith(
                () => _SeededHomeDataController(
                  HomeDataState(
                    counts: const HomeCounts(
                      devicesTotal: 12,
                      devicesOnline: 12,
                      eventsLast12h: 2,
                    ),
                    lastUpdatedAt: baseNow.subtract(const Duration(minutes: 1)),
                    recentEvents: [
                      HomeEventItem(
                        id: 'ev-no-dev',
                        title: 'Scheduled snapshot finished',
                        source: 'Synthetic job',
                        severity: AlertSeverity.info,
                        timestamp: baseNow.subtract(const Duration(hours: 1)),
                      ),
                      HomeEventItem(
                        id: 'ev-with-dev',
                        title: 'Link flap on core switch',
                        source: 'core-sw-01.example.com',
                        severity: AlertSeverity.warning,
                        deviceUid: 'sr:019a4f8b-1234-4abc-9def-0123456789ab',
                        raw: const <String, Object?>{
                          'log_name': 'snmp_trap',
                          'unmapped': <String, Object?>{'if_index': 12},
                        },
                        timestamp: baseNow.subtract(const Duration(hours: 2)),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );

        final noDevRow = find.byKey(
          const ValueKey<String>('home_event_row_ev-no-dev'),
        );
        final withDevRow = find.byKey(
          const ValueKey<String>('home_event_row_ev-with-dev'),
        );
        final listView = find.byType(ListView).first;
        await tester.scrollUntilVisible(
          withDevRow,
          160,
          scrollable: find
              .descendant(of: listView, matching: find.byType(Scrollable))
              .first,
        );
        await tester.pumpAndSettle();

        // Both rows show a trailing chevron.
        expect(
          find.descendant(
            of: noDevRow,
            matching: find.byIcon(Icons.chevron_right_rounded),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: withDevRow,
            matching: find.byIcon(Icons.chevron_right_rounded),
          ),
          findsOneWidget,
        );

        // Tap event without deviceUid -> full EventDetailScreen + View all events only.
        await tester.tap(noDevRow);
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey<String>('event_detail_screen')),
          findsOneWidget,
        );
        expect(find.text('Scheduled snapshot finished'), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('event_detail_device_card')),
          findsNothing,
        );
        final viewAllBtn = find.byKey(
          const ValueKey<String>('event_detail_view_all_button'),
        );
        await tester.ensureVisible(viewAllBtn);
        await tester.tap(viewAllBtn);
        await tester.pumpAndSettle();
        expect(openedAllEvents, 1);
        expect(openedDevices, isEmpty);

        // Tap event with deviceUid -> shows compact short ID (never raw UUID) and navigates.
        await tester.tap(withDevRow);
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey<String>('event_detail_screen')),
          findsOneWidget,
        );
        expect(find.text('sr·019a4f8b'), findsOneWidget);
        expect(
          find.text('sr:019a4f8b-1234-4abc-9def-0123456789ab'),
          findsNothing,
        );
        expect(find.text('snmp_trap'), findsOneWidget);
        await tester.tap(
          find.byKey(const ValueKey<String>('event_detail_device_card')),
        );
        await tester.pumpAndSettle();
        expect(openedDevices, <String>[
          'sr:019a4f8b-1234-4abc-9def-0123456789ab',
        ]);
      },
    );
  });

  group('HomeDashboardSwitcher sheet', () {
    testWidgets('shows house pinning, checkmark on active home, and callout', (
      tester,
    ) async {
      final store = await _seedStore(testInstallation);
      final client = _FakeHttpClient((request) {
        return _jsonResponse(200, {
          'breadcrumbs': [],
          'folders': [],
          'favorites': [],
          'templates': [],
          'dashboards': [
            {
              'id': 'dash-alpha',
              'type': 'authored',
              'title': 'Alpha board',
              'description': 'Custom operator view',
              'favorite': false,
              'template': false,
              'native': false,
              'path': [],
            },
            {
              'id': 'dash-beta',
              'type': 'authored',
              'title': 'Beta board',
              'favorite': true,
              'template': false,
              'native': false,
              'path': [
                {'id': 'f-ops', 'title': 'Ops'},
              ],
            },
          ],
        });
      });

      await tester.pumpWidget(
        _wrapApp(
          Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () => showHomeDashboardSwitcher(
                    context,
                    currentPinned: const HomeDashboardChoice(
                      id: 'dash-alpha',
                      type: 'authored',
                      title: 'Alpha board',
                    ),
                  ),
                  child: const Text('Open switcher'),
                ),
              ),
            ),
          ),
          overrides: [
            installationStoreProvider.overrideWithValue(store),
            mobileHttpClientProvider.overrideWithValue(client),
            installationsProvider.overrideWith(
              () => _SeededInstallations(
                const InstallationsState(
                  installations: [testInstallation],
                  activeId: 'inst-synthetic-1',
                ),
              ),
            ),
          ],
        ),
      );

      await tester.tap(find.text('Open switcher'));
      await tester.pumpAndSettle();

      // Active pinned dashboard has green checkmark, favorite star, and filled house icon.
      expect(find.byIcon(Icons.check_rounded), findsOneWidget);
      expect(find.byIcon(Icons.star_rounded), findsOneWidget);
      final alphaPin = tester.widget<IconButton>(
        find.byKey(
          const ValueKey<String>('dashboard_pin_home_authored_dash-alpha'),
        ),
      );
      expect((alphaPin.icon as Icon).icon, Icons.home_rounded);

      final overviewPin = tester.widget<IconButton>(
        find.byKey(const ValueKey<String>('dashboard_pin_home_overview')),
      );
      expect((overviewPin.icon as Icon).icon, Icons.home_outlined);

      expect(
        find.byKey(const ValueKey<String>('dashboard_home_callout')),
        findsOneWidget,
      );
      expect(find.textContaining('Alpha board'), findsAtLeastNWidgets(2));
    });
  });

  group('HomeDashboardSwitcher identity', () {
    testWidgets('keeps dashboards that share an id but differ in type', (
      tester,
    ) async {
      final store = await _seedStore(testInstallation);
      final client = _FakeHttpClient((request) {
        return _jsonResponse(200, {
          'breadcrumbs': [],
          'folders': [],
          'favorites': [],
          'templates': [],
          'dashboards': [
            {
              'id': 'shared-1',
              'type': 'authored',
              'title': 'Authored board',
              'favorite': false,
              'template': false,
              'native': false,
              'path': [],
            },
            {
              'id': 'shared-1',
              'type': 'package',
              'title': 'Package board',
              'favorite': false,
              'template': false,
              'native': false,
              'path': [],
            },
          ],
        });
      });

      await tester.pumpWidget(
        _wrapApp(
          Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () => showHomeDashboardSwitcher(
                    context,
                    currentPinned: const HomeDashboardChoice(
                      id: 'shared-1',
                      type: 'package',
                      title: 'Package board',
                    ),
                  ),
                  child: const Text('Open switcher'),
                ),
              ),
            ),
          ),
          overrides: [
            installationStoreProvider.overrideWithValue(store),
            mobileHttpClientProvider.overrideWithValue(client),
            installationsProvider.overrideWith(
              () => _SeededInstallations(
                const InstallationsState(
                  installations: [testInstallation],
                  activeId: 'inst-synthetic-1',
                ),
              ),
            ),
          ],
        ),
      );

      await tester.tap(find.text('Open switcher'));
      await tester.pumpAndSettle();

      expect(find.text('Authored board'), findsOneWidget);
      expect(find.text('Package board'), findsAtLeastNWidgets(1));
      Icon pinIcon(String key) =>
          tester.widget<IconButton>(find.byKey(ValueKey<String>(key))).icon
              as Icon;
      expect(
        pinIcon('dashboard_pin_home_package_shared-1').icon,
        Icons.home_rounded,
      );
      expect(
        pinIcon('dashboard_pin_home_authored_shared-1').icon,
        Icons.home_outlined,
      );
    });
  });

  group('UnackAlertBar Show vs Acknowledge rule', () {
    test('single cause helper distinguishes single vs multi-device/cause', () {
      final a1 = _syntheticAlert(
        id: '1',
        deviceUid: 'dev-1',
        title: 'Power loss',
        triggeredAt: baseNow,
      );
      final a2Same = _syntheticAlert(
        id: '2',
        deviceUid: 'dev-1',
        title: 'Power loss',
        triggeredAt: baseNow,
      );
      final a3DiffCause = _syntheticAlert(
        id: '3',
        deviceUid: 'dev-1',
        title: 'High CPU',
        triggeredAt: baseNow,
      );
      final a4DiffDevice = _syntheticAlert(
        id: '4',
        deviceUid: 'dev-2',
        title: 'Power loss',
        triggeredAt: baseNow,
      );

      expect(isSingleCauseAlertSet([a1]), isTrue);
      expect(isSingleCauseAlertSet([a1, a2Same]), isTrue);
      expect(isSingleCauseAlertSet([a1, a3DiffCause]), isFalse);
      expect(isSingleCauseAlertSet([a1, a4DiffDevice]), isFalse);
    });

    testWidgets(
      'shows Acknowledge for single cause and Show for multi-device',
      (tester) async {
        final single = _syntheticAlert(id: '1', triggeredAt: baseNow);
        await tester.pumpWidget(
          _wrapApp(
            UnackAlertBar(
              alerts: [single],
              onShow: () {},
              onAcknowledge: () {},
            ),
            platform: TargetPlatform.iOS,
          ),
        );
        expect(
          find.byKey(const ValueKey<String>('unack_alert_bar_ios_pill')),
          findsOneWidget,
        );
        expect(find.text('Acknowledge'), findsOneWidget);
        expect(find.text('Show'), findsNothing);

        final multi = [
          _syntheticAlert(id: '1', deviceUid: 'dev-1', triggeredAt: baseNow),
          _syntheticAlert(id: '2', deviceUid: 'dev-2', triggeredAt: baseNow),
        ];
        await tester.pumpWidget(
          _wrapApp(
            UnackAlertBar(alerts: multi, onShow: () {}, onAcknowledge: () {}),
            platform: TargetPlatform.android,
          ),
        );
        expect(
          find.byKey(const ValueKey<String>('unack_alert_bar_android_strip')),
          findsOneWidget,
        );
        expect(find.text('Show'), findsOneWidget);
        expect(find.text('Acknowledge'), findsNothing);
      },
    );
  });

  group('AppShell adaptive navigation', () {
    testWidgets(
      'compact AppShell keeps the floating nav and tab content above Android system bar insets',
      (tester) async {
        const size = Size(390, 844);
        const systemInsets = EdgeInsets.only(top: 24, bottom: 48);
        double? bodyBottomPadding;
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              clockProvider.overrideWithValue(_FixedClock(baseNow)),
              alertsControllerProvider.overrideWith(
                () => _SeededAlertsController(const AlertsState()),
              ),
            ],
            child: MaterialApp(
              theme: buildShiftTheme(Brightness.light, TargetPlatform.android),
              home: MediaQuery(
                data: const MediaQueryData(
                  size: size,
                  padding: systemInsets,
                  viewPadding: systemInsets,
                  disableAnimations: true,
                ),
                child: AppShell(
                  homeBuilder: (_) => Builder(
                    builder: (context) {
                      bodyBottomPadding = MediaQuery.paddingOf(context).bottom;
                      return const Text('Home Body');
                    },
                  ),
                  alertsBuilder: (_) => const Text('Alerts Body'),
                  devicesBuilder: (_) => const Text('Devices Body'),
                  exploreBuilder: (_) => const Text('Explore Body'),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final nav = find.byKey(const ValueKey<String>('app_shell_bottom_nav'));
        final pill = tester.getRect(
          find.descendant(of: nav, matching: find.byType(ClipRRect)).first,
        );
        final screenBottom = tester.getRect(find.byType(AppShell)).bottom;

        expect(
          pill.bottom,
          lessThanOrEqualTo(screenBottom - systemInsets.bottom),
        );
        expect(bodyBottomPadding, isNotNull);
        expect(screenBottom - bodyBottomPadding!, lessThanOrEqualTo(pill.top));
      },
    );

    testWidgets(
      'hides permission_required tabs, caps badge at 99+, wide rail',
      (tester) async {
        final manyUnack = [
          for (var i = 0; i < 105; i++)
            _syntheticAlert(
              id: 'a-$i',
              deviceUid: 'dev-$i',
              triggeredAt: baseNow.subtract(Duration(minutes: i)),
            ),
        ];
        const bootstrap = BootstrapInfo(
          apiLevel: 1,
          user: MobileUser(
            id: 'u-1',
            displayName: 'Alex Operator',
            email: 'alex@example.test',
            role: 'viewer',
          ),
          permissions: {'alerts.read'},
          features: {
            'devices': FeatureStatus(
              id: MobileFeatureId.devices,
              rawId: 'devices',
              available: false,
              reason: FeatureUnavailableReason.permissionRequired,
            ),
            'cameras': FeatureStatus(
              id: MobileFeatureId.cameras,
              rawId: 'cameras',
              available: false,
              reason: FeatureUnavailableReason.unknown,
            ),
          },
        );

        await tester.pumpWidget(
          _wrapApp(
            AppShell(
              bootstrapOverride: bootstrap,
              homeBuilder: (_) => const Text('Home Body'),
              alertsBuilder: (_) => const Text('Alerts Body'),
              devicesBuilder: (_) => const Text('Devices Body'),
              exploreBuilder: (_) => const Text('Explore Body'),
            ),
            size: const Size(960, 800),
            overrides: [
              clockProvider.overrideWithValue(_FixedClock(baseNow)),
              alertsControllerProvider.overrideWith(
                () => _SeededAlertsController(AlertsState(alerts: manyUnack)),
              ),
            ],
          ),
        );

        expect(
          find.byKey(const ValueKey<String>('app_shell_navigation_rail')),
          findsOneWidget,
        );
        expect(find.text('Devices'), findsNothing);
        expect(find.text('Cameras'), findsOneWidget);
        expect(find.text('99+'), findsOneWidget);
        // UnackAlertBar is hidden on Home (Home header already shows critical state).
        expect(find.byType(UnackAlertBar), findsNothing);

        // Navigate to Cameras placeholder: UnackAlertBar appears on non-Home, non-Alerts tabs.
        await tester.tap(find.text('Cameras'));
        await tester.pumpAndSettle();
        expect(find.text('Cameras require server update'), findsOneWidget);
        expect(find.byType(UnackAlertBar), findsOneWidget);

        // Navigate to Alerts tab: UnackAlertBar hides on Alerts.
        await tester.tap(find.text('Alerts'));
        await tester.pumpAndSettle();
        expect(find.byType(UnackAlertBar), findsNothing);
      },
    );

    testWidgets(
      'UnackAlertBar hidden on Home and Alerts, shown on Devices and swipe-dismissible',
      (tester) async {
        final critical = [
          _syntheticAlert(
            id: 'crit-1',
            deviceUid: 'dev-1',
            triggeredAt: baseNow.subtract(const Duration(minutes: 5)),
          ),
          _syntheticAlert(
            id: 'crit-2',
            deviceUid: 'dev-2',
            triggeredAt: baseNow.subtract(const Duration(minutes: 3)),
          ),
        ];

        await tester.pumpWidget(
          _wrapApp(
            AppShell(
              homeBuilder: (_) => const Text('Home Body'),
              alertsBuilder: (_) => const Text('Alerts Body'),
              devicesBuilder: (_) => const Text('Devices Body'),
              exploreBuilder: (_) => const Text('Explore Body'),
            ),
            size: const Size(390, 844),
            overrides: [
              clockProvider.overrideWithValue(_FixedClock(baseNow)),
              alertsControllerProvider.overrideWith(
                () => _SeededAlertsController(AlertsState(alerts: critical)),
              ),
            ],
          ),
        );

        // Hidden on Home.
        expect(find.byType(UnackAlertBar), findsNothing);

        // Hidden on Alerts.
        await tester.tap(find.text('Alerts'));
        await tester.pumpAndSettle();
        expect(find.byType(UnackAlertBar), findsNothing);

        // Shown on Devices.
        await tester.tap(find.text('Devices'));
        await tester.pumpAndSettle();
        expect(find.byType(UnackAlertBar), findsOneWidget);

        // Swipe horizontally to dismiss.
        await tester.drag(find.byType(UnackAlertBar), const Offset(400, 0));
        await tester.pumpAndSettle();
        expect(find.byType(UnackAlertBar), findsNothing);
      },
    );

    testWidgets('Devices tab offers Undo after acknowledging from the bar', (
      tester,
    ) async {
      final critical = _syntheticAlert(
        id: 'crit-undo-1',
        deviceUid: 'dev-undo-1',
        triggeredAt: baseNow.subtract(const Duration(minutes: 5)),
      );

      await tester.pumpWidget(
        _wrapApp(
          AppShell(
            initialTab: ShellTab.devices,
            homeBuilder: (_) => const Text('Home Body'),
            alertsBuilder: (_) => const Text('Alerts Body'),
            devicesBuilder: (_) => const Text('Devices Body'),
            exploreBuilder: (_) => const Text('Explore Body'),
          ),
          overrides: [
            clockProvider.overrideWithValue(_FixedClock(baseNow)),
            alertsControllerProvider.overrideWith(
              () => _SeededAlertsController(AlertsState(alerts: [critical])),
            ),
          ],
        ),
      );
      final container = ProviderScope.containerOf(
        tester.element(find.byType(AppShell)),
      );

      await tester.tap(
        find.descendant(
          of: find.byType(UnackAlertBar),
          matching: find.text('Acknowledge'),
        ),
      );
      await tester.pump();
      expect(find.text('Alert acknowledged'), findsOneWidget);
      final staged = container.read(alertsControllerProvider);
      expect(staged.findById('crit-undo-1')?.status, AlertStatus.acknowledged);

      await tester.tap(find.text('Undo'));
      await tester.pump();
      final after = container.read(alertsControllerProvider);
      expect(after.pendingBatchAck, isNull);
      expect(after.findById('crit-undo-1')?.status, AlertStatus.pending);
      expect(find.text('Alert acknowledged'), findsNothing);
    });

    testWidgets('Devices tab shows the missing-route banner and notices', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrapApp(
          AppShell(
            initialTab: ShellTab.devices,
            homeBuilder: (_) => const Text('Home Body'),
            alertsBuilder: (_) => const Text('Alerts Body'),
            devicesBuilder: (_) => const Text('Devices Body'),
            exploreBuilder: (_) => const Text('Explore Body'),
          ),
          overrides: [
            clockProvider.overrideWithValue(_FixedClock(baseNow)),
            alertsControllerProvider.overrideWith(
              () => _SeededAlertsController(
                const AlertsState(
                  serverName: 'Lab Server',
                  routeMissingBannerVisible: true,
                  notice: '1 of 2 acknowledged. 1 could not be updated.',
                ),
              ),
            ),
          ],
        ),
      );

      expect(
        find.text(ShiftAlert404Banner.messageFor('Lab Server')),
        findsOneWidget,
      );
      expect(
        find.text('1 of 2 acknowledged. 1 could not be updated.'),
        findsOneWidget,
      );

      await tester.tap(find.byTooltip('Dismiss notice'));
      await tester.pump();
      expect(
        find.text('1 of 2 acknowledged. 1 could not be updated.'),
        findsNothing,
      );

      await tester.tap(find.text('Alerts'));
      await tester.pumpAndSettle();
      expect(
        find.text(ShiftAlert404Banner.messageFor('Lab Server')),
        findsNothing,
      );
    });
  });

  group('AlertsScreen & AlertsController', () {
    testWidgets('open count includes acknowledged and sorts severity desc', (
      tester,
    ) async {
      final alerts = [
        _syntheticAlert(
          id: 'w-1',
          title: 'Warning item',
          severity: AlertSeverity.warning,
          status: AlertStatus.pending,
          triggeredAt: baseNow,
        ),
        _syntheticAlert(
          id: 'e-1',
          title: 'Emergency item',
          severity: AlertSeverity.emergency,
          status: AlertStatus.acknowledged,
          triggeredAt: baseNow.subtract(const Duration(minutes: 5)),
          acknowledgedAt: baseNow.subtract(const Duration(minutes: 1)),
        ),
        _syntheticAlert(
          id: 'c-1',
          title: 'Critical item',
          severity: AlertSeverity.critical,
          status: AlertStatus.escalated,
          triggeredAt: baseNow.subtract(const Duration(minutes: 2)),
        ),
      ];

      await tester.pumpWidget(
        _wrapApp(
          const AlertsScreen(),
          overrides: [
            clockProvider.overrideWithValue(_FixedClock(baseNow)),
            alertsControllerProvider.overrideWith(
              () => _SeededAlertsController(AlertsState(alerts: alerts)),
            ),
          ],
        ),
      );

      // Open includes acknowledged (3 total); Unacknowledged is 2.
      expect(find.text('Open 3'), findsOneWidget);
      expect(find.text('Unack 2'), findsOneWidget);
      expect(find.text('Also not acknowledged'), findsOneWidget);
      expect(find.text('Acknowledged'), findsOneWidget);

      // Unacknowledged critical alert sits in the crimson hero above
      // "Also not acknowledged" warning and "Acknowledged" items.
      final cPos = tester.getTopLeft(find.text('Critical item')).dy;
      final wPos = tester.getTopLeft(find.text('Warning item')).dy;
      final ePos = tester.getTopLeft(find.text('Emergency item')).dy;
      expect(cPos, lessThan(wPos));
      expect(wPos, lessThan(ePos));
    });

    test(
      '404 route-missing banner shown once per batch & keeps alerts unacked',
      () async {
        final store = await _seedStore(testInstallation);
        final client = _FakeHttpClient((request) {
          return MobileHttpResponse(
            statusCode: 404,
            headers: const {'content-type': 'text/html'},
            bodyBytes: Uint8List.fromList(
              utf8.encode('<html>No route found</html>'),
            ),
          );
        });

        final a1 = _syntheticAlert(id: 'a-1', triggeredAt: baseNow);
        final a2 = _syntheticAlert(id: 'a-2', triggeredAt: baseNow);

        final container = ProviderContainer(
          overrides: [
            clockProvider.overrideWithValue(_FixedClock(baseNow)),
            installationStoreProvider.overrideWithValue(store),
            mobileHttpClientProvider.overrideWithValue(client),
            installationsProvider.overrideWith(
              () => _SeededInstallations(
                const InstallationsState(
                  installations: [testInstallation],
                  activeId: 'inst-synthetic-1',
                ),
              ),
            ),
            alertsControllerProvider.overrideWith(
              () => _SeededAlertsController(AlertsState(alerts: [a1, a2])),
            ),
          ],
        );
        addTearDown(container.dispose);
        await container.read(installationsProvider.future);

        final notifier = container.read(alertsControllerProvider.notifier);
        notifier.stageBatchAck(['a-1', 'a-2']);
        await notifier.commitBatchAck();

        final after = container.read(alertsControllerProvider);
        // Stops after first route-missing 404 (single-shot per batch).
        expect(client.requests.length, 1);
        expect(after.routeMissingBannerVisible, isTrue);
        // Alerts remain unacknowledged.
        expect(
          after.alerts.every((a) => a.status == AlertStatus.pending),
          isTrue,
        );
      },
    );

    test(
      'batch snooze stops after a route-missing 404 and applies nothing',
      () async {
        final store = await _seedStore(testInstallation);
        final client = _FakeHttpClient((request) {
          return MobileHttpResponse(
            statusCode: 404,
            headers: const {'content-type': 'text/html'},
            bodyBytes: Uint8List.fromList(
              utf8.encode('<html>No route found</html>'),
            ),
          );
        });

        final a1 = _syntheticAlert(id: 'a-1', triggeredAt: baseNow);
        final a2 = _syntheticAlert(id: 'a-2', triggeredAt: baseNow);
        final a3 = _syntheticAlert(id: 'a-3', triggeredAt: baseNow);

        final container = ProviderContainer(
          overrides: [
            clockProvider.overrideWithValue(_FixedClock(baseNow)),
            installationStoreProvider.overrideWithValue(store),
            mobileHttpClientProvider.overrideWithValue(client),
            installationsProvider.overrideWith(
              () => _SeededInstallations(
                const InstallationsState(
                  installations: [testInstallation],
                  activeId: 'inst-synthetic-1',
                ),
              ),
            ),
            alertsControllerProvider.overrideWith(
              () => _SeededAlertsController(AlertsState(alerts: [a1, a2, a3])),
            ),
          ],
        );
        addTearDown(container.dispose);
        await container.read(installationsProvider.future);

        final outcome = await container
            .read(alertsControllerProvider.notifier)
            .performBatchAction(
              alertIds: const ['a-1', 'a-2', 'a-3'],
              action: AlertActionType.snooze,
              snoozeDuration: const Duration(hours: 1),
            );

        expect(client.requests.length, 1);
        expect(outcome, isNotNull);
        expect(outcome!.routeMissing, isTrue);
        expect(outcome.applied, isEmpty);
        expect(outcome.notApplied, {'a-1', 'a-2', 'a-3'});
        final after = container.read(alertsControllerProvider);
        expect(after.routeMissingBannerVisible, isTrue);
        expect(
          after.alerts.every((a) => a.status == AlertStatus.pending),
          isTrue,
        );
      },
    );

    test('partial batch summary & deleted alert reload notice', () async {
      final store = await _seedStore(testInstallation);
      final a1 = _syntheticAlert(id: 'a-1', triggeredAt: baseNow);
      final a2 = _syntheticAlert(id: 'a-2', triggeredAt: baseNow);

      final partialClient = _FakeHttpClient((request) {
        if (request.uri.path.contains('a-1')) {
          return _jsonResponse(200, {
            'applied': true,
            'alert': {
              'id': 'a-1',
              'title': a1.title,
              'severity': 'critical',
              'status': 'acknowledged',
              'triggered_at': baseNow.toIso8601String(),
            },
          });
        }
        return _jsonResponse(500, {'error': 'internal'});
      });

      final c1 = ProviderContainer(
        overrides: [
          clockProvider.overrideWithValue(_FixedClock(baseNow)),
          installationStoreProvider.overrideWithValue(store),
          mobileHttpClientProvider.overrideWithValue(partialClient),
          installationsProvider.overrideWith(
            () => _SeededInstallations(
              const InstallationsState(
                installations: [testInstallation],
                activeId: 'inst-synthetic-1',
              ),
            ),
          ),
          alertsControllerProvider.overrideWith(
            () => _SeededAlertsController(AlertsState(alerts: [a1, a2])),
          ),
        ],
      );
      addTearDown(c1.dispose);
      await c1.read(installationsProvider.future);
      c1.read(alertsControllerProvider.notifier).stageBatchAck(['a-1', 'a-2']);
      await c1.read(alertsControllerProvider.notifier).commitBatchAck();
      expect(
        c1.read(alertsControllerProvider).notice,
        '1 of 2 acknowledged. 1 could not be updated.',
      );

      final deletedClient = _FakeHttpClient((request) {
        if (request.uri.path.contains('/api/query')) {
          return _jsonResponse(200, {'results': [], 'pagination': {}});
        }
        return _jsonResponse(404, {
          'error': 'alert_not_found',
          'message': 'Alert not found',
        });
      });

      final c2 = ProviderContainer(
        overrides: [
          clockProvider.overrideWithValue(_FixedClock(baseNow)),
          installationStoreProvider.overrideWithValue(store),
          mobileHttpClientProvider.overrideWithValue(deletedClient),
          installationsProvider.overrideWith(
            () => _SeededInstallations(
              const InstallationsState(
                installations: [testInstallation],
                activeId: 'inst-synthetic-1',
              ),
            ),
          ),
          alertsControllerProvider.overrideWith(
            () => _SeededAlertsController(AlertsState(alerts: [a1])),
          ),
        ],
      );
      addTearDown(c2.dispose);
      await c2.read(installationsProvider.future);
      await c2
          .read(alertsControllerProvider.notifier)
          .performAction(alertId: 'a-1', action: AlertActionType.acknowledge);
      expect(
        c2.read(alertsControllerProvider).notice,
        'That alert was already removed on the server.',
      );
      expect(
        deletedClient.requests.any((r) => r.uri.path == '/api/query'),
        isTrue,
      );
    });

    MobileHttpResponse ackEcho(MobileHttpRequest request) {
      if (request.uri.path.contains('/api/query')) {
        return _jsonResponse(200, {'results': [], 'pagination': {}});
      }
      final segments = request.uri.pathSegments;
      return _jsonResponse(200, {
        'applied': true,
        'alert': {
          'id': segments[segments.length - 2],
          'title': 'Link down on core-sw-1',
          'severity': 'critical',
          'status': 'acknowledged',
          'triggered_at': baseNow.toIso8601String(),
        },
      });
    }

    List<String> ackedIds(_FakeHttpClient client) => [
      for (final r in client.requests)
        if (r.uri.path.endsWith('/acknowledge'))
          r.uri.pathSegments[r.uri.pathSegments.length - 2],
    ];

    Future<ProviderContainer> ackContainer(_FakeHttpClient client) async {
      final store = await _seedStore(testInstallation);
      final container = ProviderContainer(
        overrides: [
          clockProvider.overrideWithValue(_FixedClock(baseNow)),
          installationStoreProvider.overrideWithValue(store),
          mobileHttpClientProvider.overrideWithValue(client),
          installationsProvider.overrideWith(
            () => _SeededInstallations(
              const InstallationsState(
                installations: [testInstallation],
                activeId: 'inst-synthetic-1',
              ),
            ),
          ),
          alertsControllerProvider.overrideWith(
            () => _SeededAlertsController(
              AlertsState(
                alerts: [
                  _syntheticAlert(id: 'a-1', triggeredAt: baseNow),
                  _syntheticAlert(id: 'a-2', triggeredAt: baseNow),
                ],
              ),
            ),
          ),
        ],
      );
      await container.read(installationsProvider.future);
      return container;
    }

    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 10; i++) {
        await tester.pump();
      }
    }

    testWidgets(
      'staged batch ack is sent after the undo window with no undo bar shown',
      (tester) async {
        final client = _FakeHttpClient(ackEcho);
        final container = await ackContainer(client);
        addTearDown(container.dispose);

        final notifier = container.read(alertsControllerProvider.notifier);
        notifier.stageBatchAck(['a-1']);
        await tester.pump(const Duration(seconds: 4));
        await settle(tester);
        expect(ackedIds(client), isEmpty);

        await tester.pump(const Duration(seconds: 1));
        await settle(tester);
        expect(ackedIds(client), <String>['a-1']);
        final after = container.read(alertsControllerProvider);
        expect(after.pendingBatchAck, isNull);
        expect(after.findById('a-1')?.status, AlertStatus.acknowledged);
        expect(after.findById('a-2')?.status, AlertStatus.pending);
      },
    );

    testWidgets('a new staged batch sends the pending one first', (
      tester,
    ) async {
      final client = _FakeHttpClient(ackEcho);
      final container = await ackContainer(client);
      addTearDown(container.dispose);
      final notifier = container.read(alertsControllerProvider.notifier);

      notifier.stageBatchAck(['a-1']);
      notifier.stageBatchAck(['a-2']);
      await settle(tester);
      expect(ackedIds(client), <String>['a-1']);
      expect(
        container.read(alertsControllerProvider).pendingBatchAck?.alertIds,
        <String>['a-2'],
      );

      notifier.undoBatchAck();
      await tester.pump(const Duration(seconds: 6));
      await settle(tester);
      expect(ackedIds(client), <String>['a-1']);
      final after = container.read(alertsControllerProvider);
      expect(after.findById('a-1')?.status, AlertStatus.acknowledged);
      expect(after.findById('a-2')?.status, AlertStatus.pending);
    });

    testWidgets('a refresh during the undo window keeps staged acks', (
      tester,
    ) async {
      final client = _FakeHttpClient((request) {
        return _jsonResponse(200, {
          'results': [
            for (final id in ['a-1', 'a-2'])
              {
                'id': id,
                'title': 'Link down on core-sw-1',
                'severity': 'critical',
                'status': 'pending',
                'triggered_at': baseNow.toIso8601String(),
              },
          ],
          'pagination': {},
        });
      });
      final container = await ackContainer(client);
      addTearDown(container.dispose);
      final notifier = container.read(alertsControllerProvider.notifier);

      notifier.stageBatchAck(['a-1']);
      await notifier.refresh();

      final during = container.read(alertsControllerProvider);
      expect(client.requests, isNotEmpty);
      expect(during.pendingBatchAck?.alertIds, <String>['a-1']);
      expect(during.findById('a-1')?.status, AlertStatus.acknowledged);
      expect(during.findById('a-2')?.status, AlertStatus.pending);

      notifier.undoBatchAck();
      expect(
        container.read(alertsControllerProvider).findById('a-1')?.status,
        AlertStatus.pending,
      );
    });

    test('each batch request reads the current access token', () async {
      final store = await _seedStore(testInstallation);
      final client = _AsyncHttpClient((request) async {
        final segments = request.uri.pathSegments;
        final id = segments[segments.length - 2];
        if (id == 'a-1') {
          await store.saveTokens(
            testInstallation.id,
            const StoredTokens(accessToken: 'tok-rotated'),
          );
        }
        return _jsonResponse(200, {
          'applied': true,
          'alert': {
            'id': id,
            'title': 'Link down on core-sw-1',
            'severity': 'critical',
            'status': 'acknowledged',
            'triggered_at': baseNow.toIso8601String(),
          },
        });
      });
      final container = ProviderContainer(
        overrides: [
          clockProvider.overrideWithValue(_FixedClock(baseNow)),
          installationStoreProvider.overrideWithValue(store),
          mobileHttpClientProvider.overrideWithValue(client),
          installationsProvider.overrideWith(
            () => _SeededInstallations(
              const InstallationsState(
                installations: [testInstallation],
                activeId: 'inst-synthetic-1',
              ),
            ),
          ),
          alertsControllerProvider.overrideWith(
            () => _SeededAlertsController(
              AlertsState(
                alerts: [
                  _syntheticAlert(id: 'a-1', triggeredAt: baseNow),
                  _syntheticAlert(id: 'a-2', triggeredAt: baseNow),
                ],
              ),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      await container.read(installationsProvider.future);

      final outcome = await container
          .read(alertsControllerProvider.notifier)
          .performBatchAction(
            alertIds: const ['a-1', 'a-2'],
            action: AlertActionType.acknowledge,
          );

      expect(outcome?.applied.keys, unorderedEquals(<String>['a-1', 'a-2']));
      expect(
        [for (final r in client.requests) r.headers['authorization']],
        <String>['Bearer tok-synthetic', 'Bearer tok-rotated'],
      );
    });
  });

  group('AlertDetailScreen', () {
    Future<_FakeHttpClient> pumpDetailAgainst(
      WidgetTester tester,
      MobileHttpResponse Function(MobileHttpRequest request) handler,
    ) async {
      final store = await _seedStore(testInstallation);
      final client = _FakeHttpClient(handler);
      await tester.pumpWidget(
        _wrapApp(
          AlertDetailScreen(
            alertId: 'd-del-1',
            initialAlert: _syntheticAlert(id: 'd-del-1', triggeredAt: baseNow),
            devicePresenceOverride: DevicePresence.online,
          ),
          overrides: [
            clockProvider.overrideWithValue(_FixedClock(baseNow)),
            installationStoreProvider.overrideWithValue(store),
            mobileHttpClientProvider.overrideWithValue(client),
            installationsProvider.overrideWith(
              () => _SeededInstallations(
                const InstallationsState(
                  installations: [testInstallation],
                  activeId: 'inst-synthetic-1',
                ),
              ),
            ),
            alertsControllerProvider.overrideWith(
              () => _SeededAlertsController(const AlertsState()),
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      return client;
    }

    MobileHttpResponse deletedHandler(MobileHttpRequest request) {
      if (request.uri.path.contains('/api/query')) {
        return _jsonResponse(200, {'results': [], 'pagination': {}});
      }
      return _jsonResponse(404, {
        'error': 'alert_not_found',
        'message': 'Alert not found',
      });
    }

    testWidgets('deleted alert shows the removal notice, not the stale alert', (
      tester,
    ) async {
      await pumpDetailAgainst(tester, deletedHandler);
      await tester.tap(find.text('Acknowledge'));
      await tester.pumpAndSettle();

      expect(find.text('Alert not found'), findsOneWidget);
      expect(
        find.text('That alert was already removed on the server.'),
        findsOneWidget,
      );
      expect(find.text('Acknowledge'), findsNothing);
    });

    testWidgets('a second tap while acknowledging sends no second request', (
      tester,
    ) async {
      final store = await _seedStore(testInstallation);
      final gate = Completer<MobileHttpResponse>();
      final client = _AsyncHttpClient((request) {
        if (request.uri.path.endsWith('/acknowledge')) return gate.future;
        return Future.value(deletedHandler(request));
      });
      await tester.pumpWidget(
        _wrapApp(
          AlertDetailScreen(
            alertId: 'd-tap-1',
            initialAlert: _syntheticAlert(id: 'd-tap-1', triggeredAt: baseNow),
            devicePresenceOverride: DevicePresence.online,
          ),
          overrides: [
            clockProvider.overrideWithValue(_FixedClock(baseNow)),
            installationStoreProvider.overrideWithValue(store),
            mobileHttpClientProvider.overrideWithValue(client),
            installationsProvider.overrideWith(
              () => _SeededInstallations(
                const InstallationsState(
                  installations: [testInstallation],
                  activeId: 'inst-synthetic-1',
                ),
              ),
            ),
            alertsControllerProvider.overrideWith(
              () => _SeededAlertsController(const AlertsState()),
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();

      int ackRequests() => client.requests
          .where((r) => r.uri.path.endsWith('/acknowledge'))
          .length;

      await tester.tap(find.text('Acknowledge'));
      for (var i = 0; i < 10 && ackRequests() == 0; i++) {
        await tester.pump();
      }
      expect(ackRequests(), 1);
      expect(gate.isCompleted, isFalse);

      await tester.tap(find.text('Acknowledge'), warnIfMissed: false);
      await tester.pump();
      expect(ackRequests(), 1);

      gate.complete(
        _jsonResponse(404, {
          'error': 'alert_not_found',
          'message': 'Alert not found',
        }),
      );
      await tester.pumpAndSettle();
      expect(ackRequests(), 1);
    });

    testWidgets('loads device presence when none was passed in', (
      tester,
    ) async {
      final store = await _seedStore(testInstallation);
      final client = _FakeHttpClient((request) {
        if (request.uri.path.contains('/api/query') &&
            _requestSrqlQuery(request).contains('dev-lazy-1')) {
          return _jsonResponse(200, {
            'results': [
              {
                'uid': 'dev-lazy-1',
                'hostname': 'host01.example.com',
                'ip': '192.0.2.10',
                'availability_state': 'unavailable',
                'availability_changed_at': baseNow
                    .subtract(const Duration(hours: 2))
                    .toIso8601String(),
              },
            ],
            'pagination': {},
          });
        }
        return _jsonResponse(200, {'results': [], 'pagination': {}});
      });
      await tester.pumpWidget(
        _wrapApp(
          AlertDetailScreen(
            alertId: 'd-lazy-1',
            initialAlert: _syntheticAlert(
              id: 'd-lazy-1',
              deviceUid: 'dev-lazy-1',
              triggeredAt: baseNow.subtract(const Duration(minutes: 10)),
            ),
          ),
          overrides: [
            clockProvider.overrideWithValue(_FixedClock(baseNow)),
            installationStoreProvider.overrideWithValue(store),
            mobileHttpClientProvider.overrideWithValue(client),
            installationsProvider.overrideWith(
              () => _SeededInstallations(
                const InstallationsState(
                  installations: [testInstallation],
                  activeId: 'inst-synthetic-1',
                ),
              ),
            ),
            alertsControllerProvider.overrideWith(
              () => _SeededAlertsController(const AlertsState()),
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();

      final container = ProviderScope.containerOf(
        tester.element(find.byType(AlertDetailScreen)),
      );
      expect(
        container
            .read(alertsControllerProvider)
            .devicePresenceFor('dev-lazy-1'),
        DevicePresence.offline,
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('alert_detail_more_button')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('alert_detail_resolve_button')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('resolve_offline_device_dialog')),
        findsOneWidget,
      );
    });

    testWidgets('shows resolve confirmation dialog when device is offline', (
      tester,
    ) async {
      final alert = _syntheticAlert(
        id: 'd-1',
        deviceUid: 'dev-offline-1',
        triggeredAt: baseNow.subtract(const Duration(minutes: 10)),
        metadata: const {
          'on_call_plan': 'SECRET-ONCALL',
          'assignee': 'SECRET-ASSIGNEE',
          'cause': 'SECRET-CAUSE',
          'runbook': 'SECRET-RUNBOOK',
          'comments': 'SECRET-COMMENT',
        },
      );
      await tester.pumpWidget(
        _wrapApp(
          AlertDetailScreen(
            alertId: 'd-1',
            initialAlert: alert,
            devicePresenceOverride: DevicePresence.offline,
          ),
          overrides: [clockProvider.overrideWithValue(_FixedClock(baseNow))],
        ),
      );

      // Full-bleed header (no Material AppBar) + diagnostic timeline + floating bar.
      expect(find.byType(AppBar), findsNothing);
      expect(
        find.byKey(const ValueKey<String>('alert_detail_header')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('alert_detail_diagnostic_timeline')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('alert_detail_action_bar')),
        findsOneWidget,
      );
      expect(find.text('Acknowledge'), findsOneWidget);

      // Excluded fields must NEVER appear.
      expect(find.textContaining('SECRET-ONCALL'), findsNothing);
      expect(find.textContaining('SECRET-ASSIGNEE'), findsNothing);
      expect(find.textContaining('SECRET-CAUSE'), findsNothing);
      expect(find.textContaining('SECRET-RUNBOOK'), findsNothing);
      expect(find.textContaining('SECRET-COMMENT'), findsNothing);

      // Unacked alert puts Resolve in the More sheet, preserving offline dialog.
      await tester.tap(
        find.byKey(const ValueKey<String>('alert_detail_more_button')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('alert_detail_resolve_button')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('resolve_offline_device_dialog')),
        findsOneWidget,
      );
      expect(find.text('Resolve while device is offline?'), findsOneWidget);
    });

    testWidgets('acknowledged alert shows Resolve primary pill & metric lane', (
      tester,
    ) async {
      final alert = AlertRecord(
        id: 'd-ack-1',
        title: 'High packet loss on gw-2',
        severity: AlertSeverity.critical,
        status: AlertStatus.acknowledged,
        deviceUid: 'gw-2',
        metricName: 'Packet loss',
        metricValue: 18.0,
        thresholdValue: 5.0,
        triggeredAt: baseNow.subtract(const Duration(minutes: 25)),
        acknowledgedAt: baseNow.subtract(const Duration(minutes: 5)),
      );
      await tester.pumpWidget(
        _wrapApp(
          AlertDetailScreen(
            alertId: 'd-ack-1',
            initialAlert: alert,
            devicePresenceOverride: DevicePresence.online,
          ),
          overrides: [clockProvider.overrideWithValue(_FixedClock(baseNow))],
        ),
      );

      expect(find.byType(AppBar), findsNothing);
      expect(find.text('Packet loss'), findsWidgets);
      expect(find.text('Resolve'), findsOneWidget);
      expect(find.text('Acknowledge'), findsNothing);

      final header = tester.widget<Container>(
        find.byKey(const ValueKey<String>('alert_detail_header')),
      );
      final decoration = header.decoration as BoxDecoration;
      expect(decoration.color, isNot(ShiftFieldColors.light.critical));
    });

    testWidgets('snooze sheet offers 15m, 1h, 4h, 24h presets', (tester) async {
      final alert = _syntheticAlert(
        id: 'd-2',
        deviceUid: 'dev-online-1',
        triggeredAt: baseNow,
      );
      await tester.pumpWidget(
        _wrapApp(
          AlertDetailScreen(
            alertId: 'd-2',
            initialAlert: alert,
            devicePresenceOverride: DevicePresence.online,
          ),
          overrides: [clockProvider.overrideWithValue(_FixedClock(baseNow))],
        ),
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('alert_detail_snooze_button')),
      );
      await tester.pumpAndSettle();
      expect(find.text('15m'), findsOneWidget);
      expect(find.text('1h'), findsOneWidget);
      expect(find.text('4h'), findsOneWidget);
      expect(find.text('24h'), findsOneWidget);
    });
  });

  group('AppLock & Settings', () {
    testWidgets(
      'AppLockGate blocks UI and sends zero network calls while locked',
      (tester) async {
        final client = _FakeHttpClient(
          (_) => _jsonResponse(200, {'results': []}),
        );
        final lock = AppLockController(authProvider: _FakeDeviceAuth())..lock();

        await tester.pumpWidget(
          _wrapApp(
            const AppLockGate(child: _FetchOnMount()),
            overrides: [
              appLockControllerProvider.overrideWithValue(lock),
              mobileHttpClientProvider.overrideWithValue(client),
            ],
          ),
        );
        await tester.pump(const Duration(seconds: 1));
        expect(find.text('ServiceRadar is locked'), findsOneWidget);
        expect(find.text('Private Content'), findsNothing);
        expect(client.requests, isEmpty);

        await tester.tap(
          find.byKey(const ValueKey<String>('app_lock_unlock_button')),
        );
        await tester.pumpAndSettle();
        expect(find.text('ServiceRadar is locked'), findsNothing);
        expect(find.text('Private Content'), findsOneWidget);
        expect(client.requests, hasLength(1));
        expect(
          client.requests.single.uri.path,
          '/.well-known/serviceradar/mobile',
        );
      },
    );

    testWidgets(
      'cold start stays locked with no requests until the persisted timeout loads',
      (tester) async {
        final kv = InMemoryKeyValueStore();
        await InstallationStore(kv).saveLockTimeoutSeconds(300);
        final client = _FakeHttpClient(
          (_) => _jsonResponse(200, {'results': []}),
        );
        final lock = AppLockController(authProvider: _FakeDeviceAuth())
          ..beginHydration();

        await tester.pumpWidget(
          _wrapApp(
            const AppLockGate(child: _FetchOnMount()),
            overrides: [
              appLockControllerProvider.overrideWithValue(lock),
              mobileHttpClientProvider.overrideWithValue(client),
              secureKeyValueStoreProvider.overrideWithValue(kv),
            ],
          ),
        );
        expect(
          find.byKey(const ValueKey<String>('app_lock_hydrating')),
          findsOneWidget,
        );
        expect(find.text('Private Content'), findsNothing);

        final container = ProviderScope.containerOf(
          tester.element(find.byType(AppLockGate)),
        );
        await container
            .read(appLockStateProvider.notifier)
            .loadPersistedTimeout();
        await tester.pumpAndSettle();

        expect(find.text('ServiceRadar is locked'), findsOneWidget);
        expect(find.text('Private Content'), findsNothing);
        expect(client.requests, isEmpty);
      },
    );

    testWidgets('Settings shows FieldSurvey only on iOS', (tester) async {
      final kv = InMemoryKeyValueStore();
      await tester.pumpWidget(
        _wrapApp(
          const SettingsScreen(),
          platform: TargetPlatform.iOS,
          overrides: [secureKeyValueStoreProvider.overrideWithValue(kv)],
        ),
      );
      expect(find.text('FieldSurvey'), findsOneWidget);
      expect(find.text('https://serviceradar.cloud/privacy'), findsOneWidget);

      await tester.pumpWidget(
        _wrapApp(
          const SettingsScreen(),
          platform: TargetPlatform.android,
          overrides: [secureKeyValueStoreProvider.overrideWithValue(kv)],
        ),
      );
      expect(find.text('FieldSurvey'), findsNothing);
    });
  });
}
