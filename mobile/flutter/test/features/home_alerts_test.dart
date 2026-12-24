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
import 'package:serviceradar_mobile/features/home/home_screen.dart';
import 'package:serviceradar_mobile/features/home/home_state_model.dart';
import 'package:serviceradar_mobile/features/home/one_day_lanes.dart';
import 'package:serviceradar_mobile/features/home/order_of_failure_chart.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';
import 'package:serviceradar_mobile/widgets/shift_state_field.dart';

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

class _SeededAlertsController extends AlertsController {
  _SeededAlertsController(this._initial);
  final AlertsState _initial;
  @override
  AlertsState build() => _initial;
}

class _SeededHomeDataController extends HomeDataController {
  _SeededHomeDataController(this._initial);
  final HomeDataState _initial;
  @override
  HomeDataState build() => _initial;
}

class _SeededInstallations extends InstallationsNotifier {
  _SeededInstallations(this._state);
  final InstallationsState _state;
  @override
  Future<InstallationsState> build() async => _state;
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
      expect(verdict.showOrderOfFailure, isTrue);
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
    testWidgets(
      'critical header <50% height, neutral ack button, shifts after ack',
      (tester) async {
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
                () => _SeededAlertsController(AlertsState(alerts: [crit])),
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
                    failureSteps: [
                      FailureStep(
                        label: 'edge-gw-1',
                        offsetLabel: '0m',
                        timestamp: baseNow.subtract(
                          const Duration(minutes: 30),
                        ),
                      ),
                      FailureStep(
                        label: 'core-sw-1',
                        offsetLabel: '+2m',
                        timestamp: baseNow.subtract(
                          const Duration(minutes: 28),
                        ),
                      ),
                    ],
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
                    ],
                  ),
                ),
              ),
            ],
          ),
        );

        final headerSize = tester.getSize(
          find.byKey(const ValueKey<String>('home_header_constraints')),
        );
        expect(headerSize.height, lessThan(844 * 0.5));
        expect(find.byType(OrderOfFailureChart), findsOneWidget);
        expect(find.text('Overview · affected first'), findsOneWidget);
        expect(find.byType(OneDayLanes), findsOneWidget);
        expect(find.text('now'), findsOneWidget);

        // Verify primary Ack button on red field is NOT red or green.
        final ackBtn = tester.widget<FilledButton>(
          find.byKey(const ValueKey<String>('home_primary_ack_button')),
        );
        final bg = ackBtn.style?.backgroundColor?.resolve({});
        expect(bg, ShiftFieldColors.light.ink);
        expect(bg, isNot(ShiftFieldColors.light.critical));
        expect(bg, isNot(ShiftFieldColors.light.calm));

        // Tapping Acknowledge stages ack and shifts header to Open / Snooze.
        await tester.tap(
          find.byKey(const ValueKey<String>('home_primary_ack_button')),
        );
        await tester.pump();
        expect(find.text('Open'), findsOneWidget);
        expect(find.text('Snooze'), findsOneWidget);
      },
    );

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
        // UnackAlertBar visible on Home tab.
        expect(find.byType(UnackAlertBar), findsOneWidget);

        // Navigate to Cameras placeholder.
        await tester.tap(find.text('Cameras'));
        await tester.pumpAndSettle();
        expect(find.text('Cameras require server update'), findsOneWidget);

        // Navigate to Alerts tab: UnackAlertBar hides on Alerts.
        await tester.tap(find.text('Alerts'));
        await tester.pumpAndSettle();
        expect(find.byType(UnackAlertBar), findsNothing);
      },
    );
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
      expect(find.text('Open (3)'), findsOneWidget);
      expect(find.text('Unacknowledged (2)'), findsOneWidget);

      final ePos = tester.getTopLeft(find.text('Emergency item')).dy;
      final cPos = tester.getTopLeft(find.text('Critical item')).dy;
      final wPos = tester.getTopLeft(find.text('Warning item')).dy;
      expect(ePos, lessThan(cPos));
      expect(cPos, lessThan(wPos));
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
  });

  group('AlertDetailScreen', () {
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

      // Excluded fields must NEVER appear.
      expect(find.textContaining('SECRET-ONCALL'), findsNothing);
      expect(find.textContaining('SECRET-ASSIGNEE'), findsNothing);
      expect(find.textContaining('SECRET-CAUSE'), findsNothing);
      expect(find.textContaining('SECRET-RUNBOOK'), findsNothing);
      expect(find.textContaining('SECRET-COMMENT'), findsNothing);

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
            const AppLockGate(child: Text('Private Content')),
            overrides: [
              appLockControllerProvider.overrideWithValue(lock),
              mobileHttpClientProvider.overrideWithValue(client),
            ],
          ),
        );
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
