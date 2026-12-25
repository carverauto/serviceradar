import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/core/models/alert.dart';
import 'package:serviceradar_mobile/core/models/scale_models.dart';
import 'package:serviceradar_mobile/features/scale/scale.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';
import 'package:serviceradar_mobile/widgets/shift_states.dart';

Widget _wrap(Widget child) {
  return MaterialApp(
    theme: buildShiftTheme(Brightness.light, TargetPlatform.iOS),
    home: child,
  );
}

final DateTime _syntheticNow = DateTime.utc(2026, 12, 24, 10, 0);

Future<void> _useTallSurface(WidgetTester tester) async {
  await tester.binding.setSurfaceSize(const Size(800, 3200));
  addTearDown(() => tester.binding.setSurfaceSize(null));
}

Future<void> _searchScalePage(WidgetTester tester, String text) async {
  await tester.enterText(
    find.descendant(
      of: find.byType(ScaleTopBar),
      matching: find.byType(TextField),
    ),
    text,
  );
  await tester.pump();
}

Map<int, double?> _groupFractionsByCount<T>(WidgetTester tester) {
  final groups = tester.widgetList<ExpandableScaleGroup<T>>(
    find.byWidgetPredicate((w) => w is ExpandableScaleGroup<T>),
  );
  return <int, double?>{for (final g in groups) g.totalCount: g.fraction};
}

void main() {
  group('Shared scale conventions', () {
    testWidgets('<= 20 group shows caret and unfolds inline', (tester) async {
      final members = List<ScaleGroupMember<String>>.generate(
        20,
        (i) => ScaleGroupMember<String>(
          id: 'item-$i',
          item: 'Member $i',
          searchText: 'Member $i',
        ),
      );
      await tester.pumpWidget(
        _wrap(
          Scaffold(
            body: SingleChildScrollView(
              child: ExpandableScaleGroup<String>(
                title: 'Inline group',
                totalCount: 20,
                members: members,
                memberBuilder: (_, item) => ListTile(title: Text(item)),
              ),
            ),
          ),
        ),
      );

      expect(find.byIcon(Icons.expand_more_rounded), findsOneWidget);
      expect(find.byIcon(Icons.chevron_right_rounded), findsNothing);
      expect(find.text('Member 0'), findsNothing);

      await tester.tap(find.text('Inline group'));
      await tester.pumpAndSettle();
      expect(find.text('Member 0'), findsOneWidget);
      expect(find.byIcon(Icons.expand_less_rounded), findsOneWidget);
    });

    testWidgets('> 20 group shows chevron and opens sub-grouped search page', (
      tester,
    ) async {
      final members = List<ScaleGroupMember<String>>.generate(
        21,
        (i) => ScaleGroupMember<String>(
          id: 'item-$i',
          item: i < 12 ? 'Alpha node $i' : 'Beta node $i',
          searchText: i < 12 ? 'Alpha node $i' : 'Beta node $i',
        ),
      );
      await tester.pumpWidget(
        _wrap(
          Scaffold(
            body: ExpandableScaleGroup<String>(
              title: 'Large group',
              totalCount: 21,
              members: members,
              subGroupAxisLabel: 'cohort',
              subGroupKeyOf: (item) =>
                  item.startsWith('Alpha') ? 'Alpha' : 'Beta',
              memberBuilder: (_, item) => ListTile(title: Text(item)),
            ),
          ),
        ),
      );

      expect(find.byIcon(Icons.chevron_right_rounded), findsOneWidget);
      expect(find.byIcon(Icons.expand_more_rounded), findsNothing);

      await tester.tap(find.text('Large group'));
      await tester.pumpAndSettle();
      expect(find.byType(AppBar), findsNothing);
      expect(find.byType(ScaleTopBar), findsOneWidget);
      expect(find.byType(ScaleHeadline), findsOneWidget);
      expect(find.text('By cohort'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('scale_subgroup_search')),
        findsOneWidget,
      );

      await tester.enterText(
        find.byKey(const ValueKey<String>('scale_subgroup_search')),
        'Alpha node 3',
      );
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(ListTile),
          matching: find.text('Alpha node 3'),
        ),
        findsOneWidget,
      );
      expect(find.text('Beta node 15'), findsNothing);
    });

    testWidgets('ScaleSummaryRow renders no trailing glyph', (tester) async {
      await tester.pumpWidget(
        _wrap(
          const Scaffold(
            body: ScaleSummaryRow(title: 'Ended items', value: '42'),
          ),
        ),
      );
      expect(find.text('Ended items'), findsOneWidget);
      expect(find.text('42'), findsOneWidget);
      expect(find.byIcon(Icons.chevron_right_rounded), findsNothing);
      expect(find.byIcon(Icons.expand_more_rounded), findsNothing);
    });

    testWidgets('AlignedTimelineAxis places now 20pt from right edge', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(
          const Scaffold(
            body: SizedBox(
              width: 400,
              child: AlignedTimelineAxis(startLabel: '09:00', endLabel: 'now'),
            ),
          ),
        ),
      );
      final axisRect = tester.getRect(
        find.byKey(const ValueKey<String>('scale_aligned_timeline_axis')),
      );
      final nowRect = tester.getRect(
        find.byKey(const ValueKey<String>('scale_timeline_now_label')),
      );
      expect(axisRect.right - nowRect.right, closeTo(20.0, 0.5));
    });
  });

  group('ScaleAlertsScreen', () {
    testWidgets(
      'sorts emergency above critical, counts together, keeps acknowledged',
      (tester) async {
        final alerts = <AlertRecord>[
          AlertRecord(
            id: 'a-crit',
            title: 'Core uplink degraded',
            severity: AlertSeverity.critical,
            status: AlertStatus.pending,
            deviceUid: 'dev-1',
            metricName: 'loss',
            triggeredAt: _syntheticNow.subtract(const Duration(minutes: 5)),
          ),
          AlertRecord(
            id: 'a-emg',
            title: 'Primary power failed',
            severity: AlertSeverity.emergency,
            status: AlertStatus.pending,
            deviceUid: 'dev-2',
            metricName: 'power',
            triggeredAt: _syntheticNow.subtract(const Duration(minutes: 20)),
          ),
          AlertRecord(
            id: 'a-ack',
            title: 'Disk space high',
            severity: AlertSeverity.warning,
            status: AlertStatus.acknowledged,
            deviceUid: 'dev-3',
            metricName: 'disk',
            triggeredAt: _syntheticNow.subtract(const Duration(hours: 2)),
          ),
          AlertRecord(
            id: 'a-resolved',
            title: 'Old resolved alert',
            severity: AlertSeverity.emergency,
            status: AlertStatus.resolved,
            deviceUid: 'dev-4',
            triggeredAt: _syntheticNow.subtract(const Duration(days: 2)),
          ),
        ];

        await tester.pumpWidget(
          _wrap(
            ScaleAlertsScreen(
              alerts: alerts,
              now: _syntheticNow,
              deviceNames: const {'dev-1': 'edge-01', 'dev-2': 'pdu-01'},
              deviceSites: const {'dev-1': 'site-a'},
            ),
          ),
        );

        expect(find.byType(AppBar), findsNothing);
        expect(find.byType(ScaleTopBar), findsOneWidget);
        expect(find.text('2 emergency & critical alerts open'), findsOneWidget);
        expect(find.text('Old resolved alert'), findsNothing);
        expect(find.textContaining('acknowledged'), findsWidgets);

        final emgY = tester
            .getTopLeft(
              find.byKey(const ValueKey<String>('scale_alert_row_a-emg')),
            )
            .dy;
        final critY = tester
            .getTopLeft(
              find.byKey(const ValueKey<String>('scale_alert_row_a-crit')),
            )
            .dy;
        expect(emgY, lessThan(critY));
        expect(find.textContaining('emergency'), findsWidgets);
      },
    );

    final pendingCritical = AlertRecord(
      id: 'a-crit',
      title: 'Core uplink degraded',
      severity: AlertSeverity.critical,
      status: AlertStatus.pending,
      deviceUid: 'dev-1',
      metricName: 'loss',
      triggeredAt: _syntheticNow.subtract(const Duration(minutes: 5)),
    );

    Future<List<(AlertActionType, List<String>)>> stageAck(
      WidgetTester tester,
    ) async {
      final calls = <(AlertActionType, List<String>)>[];
      await tester.pumpWidget(
        _wrap(
          ScaleAlertsScreen(
            alerts: <AlertRecord>[pendingCritical],
            now: _syntheticNow,
            onBatchAction: (action, selected) async {
              calls.add((action, [for (final a in selected) a.id]));
              return null;
            },
          ),
        ),
      );
      await tester.longPress(
        find.byKey(const ValueKey<String>('scale_alert_row_a-crit')).first,
      );
      await tester.pump();
      await tester.tap(find.text('Ack'));
      await tester.pump();
      return calls;
    }

    testWidgets('batch acknowledge is sent after the undo window', (
      tester,
    ) async {
      final calls = await stageAck(tester);
      expect(calls, isEmpty);

      await tester.pump(const Duration(seconds: 4));
      expect(calls, isEmpty);

      await tester.pump(const Duration(seconds: 1));
      expect(calls, hasLength(1));
      expect(calls.single.$1, AlertActionType.acknowledge);
      expect(calls.single.$2, <String>['a-crit']);
    });

    testWidgets('Undo cancels the staged batch acknowledge', (tester) async {
      final calls = await stageAck(tester);
      await tester.tap(find.text('Undo'));
      await tester.pump(const Duration(seconds: 6));
      expect(calls, isEmpty);
    });

    testWidgets('leaving the page before the undo window still sends it', (
      tester,
    ) async {
      final calls = await stageAck(tester);
      await tester.pumpWidget(_wrap(const SizedBox.shrink()));
      expect(calls, hasLength(1));
      expect(calls.single.$2, <String>['a-crit']);
    });

    Future<void> runBatch(
      WidgetTester tester, {
      required String button,
      required AlertBatchOutcome Function(List<AlertRecord> selected) respond,
    }) async {
      await tester.pumpWidget(
        _wrap(
          ScaleAlertsScreen(
            alerts: <AlertRecord>[pendingCritical],
            now: _syntheticNow,
            serverName: 'Lab server',
            onBatchAction: (action, selected) async => respond(selected),
          ),
        ),
      );
      await tester.longPress(
        find.byKey(const ValueKey<String>('scale_alert_row_a-crit')).first,
      );
      await tester.pump();
      await tester.tap(find.text(button));
      await tester.pump();
      await tester.pump(scaleBatchUndoWindow);
      await tester.pump();
    }

    testWidgets('a resolve the server did not apply becomes visible again', (
      tester,
    ) async {
      await runBatch(
        tester,
        button: 'Resolve',
        respond: (selected) => AlertBatchOutcome(
          action: AlertActionType.resolve,
          requested: selected.length,
          applied: const <String, AlertRecord>{},
          notApplied: {for (final a in selected) a.id},
          removed: const <String>{},
          routeMissing: false,
          serverName: 'Lab server',
        ),
      );

      expect(
        find.byKey(const ValueKey<String>('scale_alert_row_a-crit')),
        findsWidgets,
      );
      expect(
        find.byKey(const ValueKey<String>('scale_alerts_notice')),
        findsOneWidget,
      );
    });

    testWidgets('an acknowledged alert no longer renders as pending', (
      tester,
    ) async {
      await runBatch(
        tester,
        button: 'Ack',
        respond: (selected) => AlertBatchOutcome(
          action: AlertActionType.acknowledge,
          requested: selected.length,
          applied: {
            for (final a in selected)
              a.id: AlertRecord(
                id: a.id,
                title: a.title,
                severity: a.severity,
                status: AlertStatus.acknowledged,
                deviceUid: a.deviceUid,
                metricName: a.metricName,
                triggeredAt: a.triggeredAt,
              ),
          },
          notApplied: const <String>{},
          removed: const <String>{},
          routeMissing: false,
          serverName: 'Lab server',
        ),
      );

      expect(find.textContaining('1 acknowledged'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('scale_alerts_notice')),
        findsNothing,
      );
    });

    testWidgets('a missing alert action route shows the upgrade banner', (
      tester,
    ) async {
      await runBatch(
        tester,
        button: 'Snooze',
        respond: (selected) => AlertBatchOutcome(
          action: AlertActionType.snooze,
          requested: selected.length,
          applied: const <String, AlertRecord>{},
          notApplied: {for (final a in selected) a.id},
          removed: const <String>{},
          routeMissing: true,
          serverName: 'Lab server',
        ),
      );

      expect(find.byType(ShiftAlert404Banner), findsOneWidget);
    });
  });

  group('ScaleBgpScreen', () {
    testWidgets('confidence unknown with stale state up never renders as Up', (
      tester,
    ) async {
      const unknownUpSession = BgpPeerSession(
        peerIp: '192.0.2.10',
        routerIp: '198.51.100.1',
        peerAsn: 64512,
        confidence: 'unknown',
        state: 'up',
      );
      const confirmedUpSession = BgpPeerSession(
        peerIp: '192.0.2.11',
        routerIp: '198.51.100.2',
        peerAsn: 64513,
        confidence: 'high',
        state: 'established',
      );
      const confirmedDownSession = BgpPeerSession(
        peerIp: '192.0.2.12',
        routerIp: '198.51.100.3',
        peerAsn: 64514,
        confidence: 'high',
        state: 'down',
      );

      expect(
        classifyBgpPeerSession(unknownUpSession),
        ScaleBgpEffectiveState.unknown,
      );
      expect(
        classifyBgpPeerSession(confirmedUpSession),
        ScaleBgpEffectiveState.up,
      );
      expect(
        classifyBgpPeerSession(confirmedDownSession),
        ScaleBgpEffectiveState.down,
      );

      await tester.pumpWidget(
        _wrap(
          ScaleBgpScreen(
            now: _syntheticNow,
            peers: const <ScaleBgpPeer>[
              ScaleBgpPeer(
                session: unknownUpSession,
                routerName: 'rtr-silent-01',
                flapCount: 5,
                routerSilent: true,
              ),
              ScaleBgpPeer(
                session: confirmedUpSession,
                routerName: 'rtr-live-02',
              ),
              ScaleBgpPeer(
                session: confirmedDownSession,
                routerName: 'rtr-live-03',
                flapCount: 2,
              ),
            ],
          ),
        ),
      );

      expect(find.byType(AppBar), findsNothing);
      expect(find.byType(ScaleTopBar), findsOneWidget);
      expect(find.text('1 BGP peer is down'), findsOneWidget);
      expect(find.textContaining('silent router'), findsWidgets);
      expect(find.text('1 up · 1 down · 1 unknown'), findsOneWidget);

      final dotContainer = tester.widget<Container>(
        find.byKey(const ValueKey<String>('scale_bgp_dot_192.0.2.10_unknown')),
      );
      final decoration = dotContainer.decoration! as BoxDecoration;
      final palette = ShiftPalette.fromBrightness(
        Brightness.light,
        TargetPlatform.iOS,
      );
      expect(decoration.color, equals(palette.status.unknown.fill));
      expect(decoration.color, isNot(equals(palette.status.ok.fill)));
    });
  });

  group('ScaleAnomaliesScreen', () {
    testWidgets('shows distinct device count and centers anomaly on chart', (
      tester,
    ) async {
      final center = DateTime.utc(2026, 12, 24, 9, 30);
      final series = <AnomalyEvidencePoint>[
        AnomalyEvidencePoint(
          timestamp: center.subtract(const Duration(minutes: 30)),
          value: 10,
        ),
        AnomalyEvidencePoint(
          timestamp: center.subtract(const Duration(minutes: 10)),
          value: 12,
        ),
        AnomalyEvidencePoint(timestamp: center, value: 88),
        AnomalyEvidencePoint(
          timestamp: center.add(const Duration(minutes: 10)),
          value: 74,
        ),
        AnomalyEvidencePoint(
          timestamp: center.add(const Duration(minutes: 30)),
          value: 60,
        ),
      ];

      expect(
        ScaleAnomalyCenteredChart.normalizedX(
          timestamp: center,
          anomalyAt: center,
          windowHalfSpan: const Duration(minutes: 30),
        ),
        equals(0.0),
      );

      final items = <ScaleAnomalyItem>[
        ScaleAnomalyItem(
          episode: AnomalyEpisode(
            episodeUid: 'ep-1',
            status: 'open',
            deviceUid: 'dev-a',
            metricName: 'cpu_busy_percent',
            severityId: 5,
            openedAt: center,
            lastSeenAt: _syntheticNow,
          ),
          deviceName: 'host-a',
          metricClass: 'compute',
          currentValue: 88,
          usualValue: 12,
          unit: '%',
          anomalyAt: center,
          series: series,
        ),
        ScaleAnomalyItem(
          episode: AnomalyEpisode(
            episodeUid: 'ep-2',
            status: 'open',
            deviceUid: 'dev-a',
            metricName: 'memory_used_percent',
            severityId: 3,
            openedAt: center,
            lastSeenAt: _syntheticNow,
          ),
          deviceName: 'host-a',
          metricClass: 'compute',
        ),
      ];

      await tester.pumpWidget(
        _wrap(ScaleAnomaliesScreen(anomalies: items, now: _syntheticNow)),
      );
      expect(find.byType(AppBar), findsNothing);
      expect(find.byType(ScaleTopBar), findsOneWidget);
      expect(find.byType(ScaleComparisonLegend), findsOneWidget);
      expect(find.text('2 open anomalies on 1 device'), findsOneWidget);

      await tester.tap(find.text('host-a'));
      await tester.pumpAndSettle();
      expect(find.byType(ScaleDualBar), findsOneWidget);
      await tester.tap(find.text('cpu_busy_percent'));
      await tester.pumpAndSettle();
      expect(find.byType(AppBar), findsNothing);
      expect(find.byType(ScaleTopBar), findsOneWidget);

      final chartRect = tester.getRect(
        find.byKey(const ValueKey<String>('scale_anomaly_centered_chart')),
      );
      final markerRect = tester.getRect(
        find.byKey(const ValueKey<String>('scale_anomaly_center_marker')),
      );
      final plotLeft =
          chartRect.left + ScaleAnomalyCenteredChart.yAxisReservedWidth;
      final plotCenterX = plotLeft + (chartRect.right - plotLeft) / 2;
      expect(markerRect.center.dx, closeTo(plotCenterX, 1.5));
      expect(find.text('Now'), findsOneWidget);
      expect(find.text('Usual'), findsOneWidget);
    });

    testWidgets(
      'auto-switches to All recent when no open anomalies exist and opens detail',
      (tester) async {
        final center = DateTime.utc(2026, 12, 24, 9, 30);
        final items = <ScaleAnomalyItem>[
          ScaleAnomalyItem(
            episode: AnomalyEpisode(
              episodeUid: 'ep-cleared-1',
              status: 'cleared',
              deviceUid: 'dev-cleared',
              metricName: 'cpu_busy_percent',
              severityId: 4,
              openedAt: center,
              lastSeenAt: center,
            ),
            deviceName: 'node-alpha',
            metricClass: 'compute',
          ),
          ScaleAnomalyItem(
            episode: AnomalyEpisode(
              episodeUid: 'ep-stale-2',
              status: 'stale_closed',
              deviceUid: 'dev-stale',
              metricName: 'memory_used_percent',
              severityId: 3,
              openedAt: center,
              lastSeenAt: center,
            ),
            deviceName: 'node-beta',
            metricClass: 'compute',
          ),
        ];

        await tester.pumpWidget(
          _wrap(ScaleAnomaliesScreen(anomalies: items, now: _syntheticNow)),
        );

        expect(
          find.text('0 open · 2 recent anomalies on 2 devices'),
          findsOneWidget,
        );
        expect(find.text('Recent anomaly groups'), findsOneWidget);

        await tester.tap(find.text('node-alpha'));
        await tester.pumpAndSettle();
        expect(find.text('Cleared'), findsOneWidget);

        await tester.tap(find.text('node-beta'));
        await tester.pumpAndSettle();
        expect(find.text('Closed'), findsOneWidget);

        // Tapping a non-open anomaly opens the detail screen.
        await tester.tap(find.text('cpu_busy_percent'));
        await tester.pumpAndSettle();
        expect(find.byType(ScaleAnomalyDetailScreen), findsOneWidget);
      },
    );

    testWidgets('switching status filter toggles Open and All recent views', (
      tester,
    ) async {
      await _useTallSurface(tester);
      final items = <ScaleAnomalyItem>[
        ScaleAnomalyItem(
          episode: AnomalyEpisode(
            episodeUid: 'ep-open-1',
            status: 'open',
            deviceUid: 'dev-1',
            metricName: 'disk_busy',
            severityId: 5,
            lastSeenAt: _syntheticNow,
          ),
          deviceName: 'srv-open',
        ),
        ScaleAnomalyItem(
          episode: AnomalyEpisode(
            episodeUid: 'ep-cleared-1',
            status: 'cleared',
            deviceUid: 'dev-2',
            metricName: 'net_drops',
            severityId: 3,
            lastSeenAt: _syntheticNow,
          ),
          deviceName: 'srv-cleared',
        ),
      ];

      await tester.pumpWidget(
        _wrap(ScaleAnomaliesScreen(anomalies: items, now: _syntheticNow)),
      );

      expect(find.text('1 open anomaly on 1 device'), findsOneWidget);
      await tester.tap(find.text('All recent'));
      await tester.pump();
      expect(find.text('2 anomalies (1 open) on 2 devices'), findsOneWidget);
    });
  });

  group('ScaleEventsScreen', () {
    testWidgets('orders worst severity first with aligned now timeline', (
      tester,
    ) async {
      final events = <ScaleEventRecord>[
        ScaleEventRecord(
          event: NetworkEvent(
            id: 'e-info',
            logName: 'routine_sync',
            message: 'Routine sync complete',
            deviceHostname: 'srv-01',
            time: _syntheticNow.subtract(const Duration(minutes: 10)),
          ),
          severityId: 1,
          count: 50,
        ),
        ScaleEventRecord(
          event: NetworkEvent(
            id: 'e-crit',
            logName: 'link_fault',
            message: 'Core link dropped',
            deviceHostname: 'rtr-01',
            time: _syntheticNow.subtract(const Duration(minutes: 5)),
          ),
          severityId: 5,
          count: 3,
        ),
        ScaleEventRecord(
          event: NetworkEvent(
            id: 'e-surge',
            logName: 'state_change',
            message: 'Device changed state',
            deviceHostname: 'srv-02',
            time: _syntheticNow.subtract(const Duration(minutes: 15)),
          ),
          severityId: 1,
          count: 120,
          baselineCount: 20,
        ),
      ];

      await tester.pumpWidget(
        _wrap(ScaleEventsScreen(events: events, now: _syntheticNow)),
      );

      expect(find.byType(AppBar), findsNothing);
      expect(find.byType(ScaleTopBar), findsOneWidget);
      expect(find.text('Search events'), findsOneWidget);
      expect(find.text('More than yesterday'), findsOneWidget);
      expect(find.byType(ScaleComparisonLegend), findsOneWidget);
      expect(find.byType(ScaleDualBar), findsOneWidget);
      expect(find.text('3 critical events in last 24h'), findsOneWidget);
      final headlineText = tester.widget<Text>(
        find.byKey(const ValueKey<String>('scale_headline_text')),
      );
      expect(headlineText.style?.fontSize, equals(36));
      expect(find.text('Core link dropped'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('scale_timeline_now_label')),
        findsOneWidget,
      );

      await tester.scrollUntilVisible(
        find.text('routine_sync'),
        200,
        scrollable: find.byWidgetPredicate(
          (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
        ),
      );
      final critY = tester.getTopLeft(find.text('link_fault')).dy;
      final infoY = tester.getTopLeft(find.text('routine_sync')).dy;
      expect(critY, lessThan(infoY));
    });
  });

  group('ScalePortsScreen', () {
    testWidgets(
      'filters ports that matter, shows dark block, quiet other count, noticed at, missing speed',
      (tester) async {
        final reading = DateTime.utc(2026, 12, 24, 9, 16);
        final ports = <ScalePortRecord>[
          // Important WAN port with link down.
          ScalePortRecord(
            port: PortThatMatters(
              deviceId: 'rtr-02',
              interfaceUid: 'wan-1',
              ifName: 'wan-1',
              ifAdminStatus: 1,
              ifOperStatus: 2,
              inErrors: 5,
              outErrors: 5,
              speedBps: BigInt.from(1000000000),
            ),
            ifIndex: 1,
            deviceName: 'core-rtr-02',
            site: 'campus-west',
            classifications: const <String>['WAN'],
            noticedAt: reading,
            inPackets: 1000,
            outPackets: 1000,
            rateBps: 850000000,
          ),
          // 12 contiguous down ports on access-sw-09 (dark block!).
          for (var i = 1; i <= 12; i++)
            ScalePortRecord(
              port: PortThatMatters(
                deviceId: 'sw-09',
                interfaceUid: 'sw09-p$i',
                ifName: 'gi0/$i',
                ifAdminStatus: 1,
                ifOperStatus: 2,
              ),
              ifIndex: i,
              deviceName: 'access-sw-09',
              site: 'campus-west',
              noticedAt: reading,
            ),
          // 2 isolated non-important down ports (quiet non-red summary line).
          ScalePortRecord(
            port: const PortThatMatters(
              deviceId: 'sw-10',
              interfaceUid: 'sw10-p3',
              ifName: 'gi0/3',
              ifAdminStatus: 1,
              ifOperStatus: 2,
            ),
            ifIndex: 3,
            deviceName: 'access-sw-10',
            noticedAt: reading,
            rateBps: 500000, // lacks speedBps -> skipped from utilization!
          ),
          ScalePortRecord(
            port: const PortThatMatters(
              deviceId: 'sw-10',
              interfaceUid: 'sw10-p8',
              ifName: 'gi0/8',
              ifAdminStatus: 1,
              ifOperStatus: 2,
            ),
            ifIndex: 8,
            deviceName: 'access-sw-10',
            noticedAt: reading,
          ),
        ];

        final blocks = detectPortDarkBlocks(ports);
        expect(blocks.length, 1);
        expect(blocks.first.count, 12);

        await tester.pumpWidget(
          _wrap(
            ScalePortsScreen(
              ports: ports,
              silentDeviceCount: 2,
              silentDevicePortCount: 48,
            ),
          ),
        );

        expect(find.byType(AppBar), findsNothing);
        expect(find.byType(ScaleTopBar), findsOneWidget);
        expect(find.text('All'), findsNothing);
        expect(find.text('13 important ports lost their link'), findsOneWidget);
        expect(find.textContaining('noticed at'), findsWidgets);
        expect(
          find.text('2 other ports are down and not marked important'),
          findsOneWidget,
        );
        expect(
          find.textContaining('1 port lacks a known speed'),
          findsOneWidget,
        );
        expect(
          find.textContaining('2 devices do not answer; their 48 ports'),
          findsOneWidget,
        );
      },
    );
  });

  group('ScalePortRecord.fromSrqlRow', () {
    testWidgets(
      'live in:interfaces rows keep WAN importance and the oper-status transition time',
      (tester) async {
        final records = <Map<String, Object?>>[
          {
            'device_id': 'sr:rtr-01',
            'interface_uid': 'ifindex:1',
            'if_index': 1,
            'if_name': 'wan0',
            'if_admin_status': 1,
            'if_oper_status': 2,
            'interface_kind': 'wan',
            'favorited': false,
            'timestamp': '2026-12-24T10:00:00Z',
            'oper_status_changed_at': '2026-12-24T09:16:00Z',
          },
          {
            'device_id': 'sr:sw-01',
            'interface_uid': 'ifindex:7',
            'if_index': 7,
            'if_name': 'gi0/7',
            'if_admin_status': 1,
            'if_oper_status': 2,
            'interface_kind': 'access',
            'timestamp': '2026-12-24T10:00:00Z',
          },
        ].map(ScalePortRecord.fromSrqlRow).toList();

        expect(records[0].isExplicitlyImportant, isTrue);
        expect(records[0].noticedAt, DateTime.utc(2026, 12, 24, 9, 16));
        expect(records[1].isExplicitlyImportant, isFalse);
        expect(records[1].noticedAt, DateTime.utc(2026, 12, 24, 10));

        await tester.pumpWidget(_wrap(ScalePortsScreen(ports: records)));
        expect(find.text('No important ports lost link'), findsNothing);
        expect(find.textContaining('noticed at'), findsWidgets);
      },
    );
  });

  group('ScaleRequestsScreen', () {
    testWidgets(
      'enforces and states minimum sample threshold with matching bars',
      (tester) async {
        const services = <ScaleServiceStat>[
          ScaleServiceStat(
            serviceName: 'checkout-api',
            requestCount: 5000,
            errorCount: 250, // 5.0%
            p95Ms: 400,
            p99Ms: 900,
          ),
          ScaleServiceStat(
            serviceName: 'billing-api',
            requestCount: 4000,
            errorCount: 100, // 2.5%
            p95Ms: 1200,
            p99Ms: 2100,
          ),
          ScaleServiceStat(
            serviceName: 'tiny-canary',
            requestCount: 10, // below 1,000 -> excluded!
            errorCount: 9, // 90% error rate must NOT appear!
            p95Ms: 5000,
            p99Ms: 9000,
          ),
        ];

        await tester.pumpWidget(
          _wrap(
            const ScaleRequestsScreen(services: services, minSamples: 1000),
          ),
        );

        expect(find.byType(AppBar), findsNothing);
        expect(find.byType(ScaleTopBar), findsOneWidget);
        expect(
          find.text('Services with at least 1,000 requests in the last hour'),
          findsOneWidget,
        );
        expect(find.text('tiny-canary'), findsNothing);
        expect(
          find.textContaining('1 service was below 1,000 requests'),
          findsOneWidget,
        );
        expect(find.text('5.0%'), findsOneWidget);
        expect(find.text('2.5%'), findsOneWidget);

        final fills = tester
            .widgetList<FractionallySizedBox>(
              find.ancestor(
                of: find.byKey(const ValueKey<String>('scale_metric_bar_fill')),
                matching: find.byType(FractionallySizedBox),
              ),
            )
            .toList();
        expect(fills.length, 2);
        expect(fills[0].widthFactor, closeTo(1.0, 0.001));
        expect(fills[1].widthFactor, closeTo(0.5, 0.001));
      },
    );
  });

  group('ScaleWeaknessesScreen', () {
    testWidgets(
      'counts distinct CVEs and devices and stays usable without StarRocks',
      (tester) async {
        const assessments = <ScaleWeaknessRecord>[
          ScaleWeaknessRecord(
            assessment: VulnerabilityAssessment(
              cveId: 'CVE-2026-0001',
              status: 'active',
              kev: true,
              deviceUid: 'dev-1',
              severity: 'critical',
            ),
            packageName: 'openssl',
            fixedVersion: '3.2.1',
          ),
          // Same CVE on same device, second package -> MUST NOT inflate counts.
          ScaleWeaknessRecord(
            assessment: VulnerabilityAssessment(
              cveId: 'CVE-2026-0001',
              status: 'active',
              kev: true,
              deviceUid: 'dev-1',
              severity: 'critical',
            ),
            packageName: 'libssl',
            fixedVersion: '3.2.1',
          ),
          ScaleWeaknessRecord(
            assessment: VulnerabilityAssessment(
              cveId: 'CVE-2026-0001',
              status: 'active',
              kev: true,
              deviceUid: 'dev-2',
              severity: 'critical',
            ),
            packageName: 'openssl',
            fixedVersion: '3.2.1',
          ),
          ScaleWeaknessRecord(
            assessment: VulnerabilityAssessment(
              cveId: 'CVE-2026-0002',
              status: 'active',
              kev: false,
              deviceUid: 'dev-2',
              severity: 'high',
            ),
            exploitAvailable: true,
            packageName: 'curl',
            fixedVersion: '8.9.0',
          ),
        ];

        await tester.pumpWidget(
          _wrap(
            ScaleWeaknessesScreen(
              summary: ScaleWeaknessSummary.fromRecords(assessments),
              starRocksAvailable: false,
            ),
          ),
        );

        expect(find.byType(AppBar), findsNothing);
        expect(find.byType(ScaleTopBar), findsOneWidget);
        expect(find.text('All'), findsNothing);
        expect(
          find.byKey(
            const ValueKey<String>('scale_weaknesses_starrocks_banner'),
          ),
          findsOneWidget,
        );
        expect(find.text('2 CVEs on 2 devices'), findsOneWidget);
        expect(find.textContaining('4 total assessment rows'), findsOneWidget);
        expect(find.text('CVE-2026-0001'), findsOneWidget);
        expect(find.text('CVE-2026-0002'), findsOneWidget);
      },
    );
  });

  group('Scale SRQL row parsing', () {
    // Column names below come from the Rust SRQL SELECT lists and stats
    // payload keys (rust/srql/src/query/anomalies.rs, bmp_peer_sessions.rs,
    // events.rs, trace_summaries.rs, endpoint_vulnerability_assessments.rs).
    test('AnomalyEpisode reads anomaly_episodes columns', () {
      final episode = AnomalyEpisode.fromJson(<String, Object?>{
        'episode_uid': 'ep-9',
        'status': 'open',
        'device_uid': 'dev-9',
        'metric_name': 'if_in_errors',
        'metric_class': 'interface',
        'severity_id': 4,
        'peak_severity_id': 5,
        'opened_at': '2026-12-24T09:30:00Z',
        'last_seen_at': '2026-12-24T09:55:00Z',
        'peak_score': 7.5,
      });
      expect(episode.severity, 'high');
      expect(episode.peakSeverityId, 5);
      expect(episode.openedAt, DateTime.utc(2026, 12, 24, 9, 30));
      expect(episode.peakScore, 7.5);
      final item = ScaleAnomalyItem(episode: episode);
      expect(item.displayMetricClass, 'interface');
      expect(item.effectiveAnomalyAt, DateTime.utc(2026, 12, 24, 9, 30));
    });

    test('withTransitions builds evidence from anomaly_transitions rows', () {
      final item =
          ScaleAnomalyItem(
            episode: const AnomalyEpisode(episodeUid: 'ep-9', status: 'open'),
          ).withTransitions(<AnomalyTransition>[
            AnomalyTransition.fromJson(const <String, Object?>{
              'episode_uid': 'ep-9',
              'transition': 'update',
              'sample_value': 40.0,
              'drift_target': 10.0,
              'observed_at': '2026-12-24T09:40:00Z',
            }),
            AnomalyTransition.fromJson(const <String, Object?>{
              'episode_uid': 'ep-9',
              'transition': 'open',
              'sample_value': 30.0,
              'drift_target': 9.0,
              'observed_at': '2026-12-24T09:30:00Z',
            }),
          ]);
      expect(item.series.map((p) => p.value), <double>[30.0, 40.0]);
      expect(item.currentValue, 40.0);
      expect(item.usualValue, 10.0);
    });

    test('BGP peers read bmp_peer_sessions columns and join flap stats', () {
      final peers = ScaleBgpPeer.fromSessionRows(
        const <Map<String, Object?>>[
          <String, Object?>{
            'router_ip': '198.51.100.1',
            'peer_ip': '192.0.2.10',
            'peer_asn': 64512,
            'state': 'down',
            'confidence': 'live',
            'last_transition_at': '2026-12-24T08:00:00Z',
            'last_reason': 'hold timer expired',
            'unknown_or_down_since': '2026-12-24T08:00:00Z',
          },
          <String, Object?>{
            'router_ip': '198.51.100.2',
            'peer_ip': '192.0.2.11',
            'state': 'up',
            'confidence': 'unknown',
          },
        ],
        const <Map<String, Object?>>[
          <String, Object?>{
            'router_ip': '198.51.100.1',
            'peer_ip': '192.0.2.10',
            'flaps': 6,
          },
        ],
      );
      expect(peers[0].session.lastChangedAt, DateTime.utc(2026, 12, 24, 8));
      expect(peers[0].session.reason, 'hold timer expired');
      expect(peers[0].flapCount, 6);
      expect(peers[0].unknownOrDownSince, DateTime.utc(2026, 12, 24, 8));
      expect(peers[0].effectiveState, ScaleBgpEffectiveState.down);
      expect(peers[1].flapCount, 0);
      expect(peers[1].effectiveState, ScaleBgpEffectiveState.unknown);
    });

    test('BGP fallback keeps newest event per peer and counts peer_down', () {
      final peers = ScaleBgpPeer.fromEventRows(const <Map<String, Object?>>[
        <String, Object?>{
          'router_ip': '198.51.100.1',
          'peer_ip': '',
          'event_type': 'initiation',
          'time': '2026-12-24T07:00:00Z',
        },
        <String, Object?>{
          'router_ip': '198.51.100.1',
          'event_type': 'termination',
          'time': '2026-12-24T07:30:00Z',
        },
        <String, Object?>{
          'router_ip': '198.51.100.1',
          'peer_ip': '192.0.2.10',
          'event_type': 'peer_down',
          'time': '2026-12-24T08:00:00Z',
        },
        <String, Object?>{
          'router_ip': '198.51.100.1',
          'peer_ip': '192.0.2.10',
          'event_type': 'peer_up',
          'time': '2026-12-24T09:00:00Z',
        },
      ]);
      expect(peers, hasLength(1));
      expect(peers.single.session.peerIp, '192.0.2.10');
      expect(peers.single.session.eventType, 'peer_up');
      expect(peers.single.flapCount, 1);
    });

    test('grouped events rows become aggregated records', () {
      final record = ScaleEventRecord.fromRow(const <String, Object?>{
        'severity_id': 5,
        'log_name': 'link_fault',
        'device': 'Unknown',
        'events': 42,
      });
      expect(record.aggregated, isTrue);
      expect(record.count, 42);
      expect(record.severityLabel, 'Critical');
      expect(record.displayDevice, 'Unknown device');

      final raw = ScaleEventRecord.fromRow(const <String, Object?>{
        'id': 'e-1',
        'severity_id': 2,
        'log_name': 'routine_sync',
        'time': '2026-12-24T09:00:00Z',
      });
      expect(raw.aggregated, isFalse);
      expect(raw.count, 1);
    });

    testWidgets('grouped events never claim missing timestamps', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(
          ScaleEventsScreen(
            now: _syntheticNow,
            events: <ScaleEventRecord>[
              ScaleEventRecord.fromRow(const <String, Object?>{
                'severity_id': 5,
                'log_name': 'link_fault',
                'device': 'dev-1',
                'events': 7,
              }),
            ],
          ),
        ),
      );
      expect(find.text('7 critical events in last 24h'), findsOneWidget);
      expect(find.textContaining('lack a timestamp'), findsNothing);
    });

    test('request stats use server totals and keep sub-threshold services', () {
      final services = ScaleServiceStat.fromStatsRows(
        const <Map<String, Object?>>[
          <String, Object?>{
            'root_service_name': 'checkout',
            'total': 4000,
            'errors': 40,
            'p95_ms': 250.0,
            'p99_ms': 900.0,
          },
        ],
        const <Map<String, Object?>>[
          <String, Object?>{
            'root_service_name': 'checkout',
            'root_span_name': 'POST /pay',
            'total': 3000,
            'errors': 30,
            'p95_ms': 300.0,
            'p99_ms': 950.0,
          },
          <String, Object?>{
            'root_service_name': 'search',
            'root_span_name': 'GET /q',
            'total': 200,
            'errors': 2,
            'p95_ms': 80.0,
            'p99_ms': 120.0,
          },
        ],
      );
      expect(services, hasLength(2));
      final checkout = services.firstWhere((s) => s.serviceName == 'checkout');
      expect(checkout.requestCount, 4000);
      expect(checkout.errorRatePercent, closeTo(1.0, 1e-9));
      expect(checkout.p99Ms, 900.0);
      expect(checkout.operations.single.operationName, 'POST /pay');
      final search = services.firstWhere((s) => s.serviceName == 'search');
      expect(search.requestCount, 200);
    });

    test('weakness summary uses server distinct counts', () {
      final summary = ScaleWeaknessSummary.fromStats(
        totals: const <String, Object?>{'rows': 10, 'cves': 3, 'devices': 4},
        kevTotals: const <String, Object?>{'rows': 4, 'cves': 1, 'devices': 2},
        cveRows: const <Map<String, Object?>>[
          <String, Object?>{
            'cve_id': 'CVE-2026-0001',
            'severity': 'critical',
            'kev': true,
            'exploit_available': false,
            'devices': 2,
            'rows': 4,
          },
          <String, Object?>{
            'cve_id': 'CVE-2026-0002',
            'severity': 'medium',
            'kev': false,
            'exploit_available': false,
            'devices': 3,
            'rows': 6,
          },
        ],
        packageRows: const <Map<String, Object?>>[
          <String, Object?>{
            'package_name': 'openssl',
            'fixed_version': '3.2.1',
            'devices': 2,
            'cves': 1,
            'rows': 4,
          },
          <String, Object?>{
            'package_name': 'curl',
            'fixed_version': null,
            'devices': 3,
            'cves': 2,
            'rows': 6,
          },
        ],
      );
      expect(summary.cves, 3);
      expect(summary.devices, 4);
      expect(summary.kevCves, 1);
      expect(summary.missingFixRows, 6);
      expect(
        summary.byCve.firstWhere((g) => g.title == 'CVE-2026-0001').tier,
        ScaleWeaknessTier.kev,
      );
      expect(
        summary.byPackageFix.map((g) => g.title),
        containsAll(<String>['openssl · Fix: 3.2.1', 'curl · No fix listed']),
      );
    });
  });

  group('Scale search and proportional bars', () {
    testWidgets('alerts bars scale to the largest group, not the first', (
      tester,
    ) async {
      await _useTallSurface(tester);
      final alerts = <AlertRecord>[
        AlertRecord(
          id: 'a-emg',
          title: 'Primary power failed',
          severity: AlertSeverity.emergency,
          status: AlertStatus.pending,
          deviceUid: 'dev-2',
          metricName: 'power',
          triggeredAt: _syntheticNow.subtract(const Duration(minutes: 20)),
        ),
        for (var i = 0; i < 3; i++)
          AlertRecord(
            id: 'a-disk-$i',
            title: 'Disk space high $i',
            severity: AlertSeverity.warning,
            status: AlertStatus.pending,
            deviceUid: 'dev-disk-$i',
            metricName: 'disk',
            triggeredAt: _syntheticNow.subtract(Duration(minutes: 30 + i)),
          ),
      ];

      await tester.pumpWidget(
        _wrap(ScaleAlertsScreen(alerts: alerts, now: _syntheticNow)),
      );

      final fractions = _groupFractionsByCount<AlertRecord>(tester);
      expect(fractions[3], closeTo(1.0, 1e-9));
      expect(fractions[1], closeTo(1 / 3, 1e-9));
    });

    testWidgets('emergency & critical section honors the search query', (
      tester,
    ) async {
      await _useTallSurface(tester);
      final alerts = <AlertRecord>[
        AlertRecord(
          id: 'a-emg',
          title: 'Primary power failed',
          severity: AlertSeverity.emergency,
          status: AlertStatus.pending,
          deviceUid: 'dev-2',
          metricName: 'power',
          triggeredAt: _syntheticNow.subtract(const Duration(minutes: 20)),
        ),
        AlertRecord(
          id: 'a-crit',
          title: 'Core uplink degraded',
          severity: AlertSeverity.critical,
          status: AlertStatus.pending,
          deviceUid: 'dev-1',
          metricName: 'loss',
          triggeredAt: _syntheticNow.subtract(const Duration(minutes: 5)),
        ),
      ];

      await tester.pumpWidget(
        _wrap(ScaleAlertsScreen(alerts: alerts, now: _syntheticNow)),
      );
      expect(
        find.byKey(const ValueKey<String>('scale_alert_row_a-emg')),
        findsWidgets,
      );

      await _searchScalePage(tester, 'uplink');

      expect(
        find.byKey(const ValueKey<String>('scale_alert_row_a-emg')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('scale_alert_row_a-crit')),
        findsWidgets,
      );
    });

    testWidgets('anomalies keep ended count and bars independent of search', (
      tester,
    ) async {
      await _useTallSurface(tester);
      ScaleAnomalyItem item(
        String uid,
        String status,
        String device,
        int severityId,
      ) => ScaleAnomalyItem(
        episode: AnomalyEpisode(
          episodeUid: uid,
          status: status,
          deviceUid: 'uid-$device',
          metricName: 'metric_$uid',
          severityId: severityId,
          lastSeenAt: _syntheticNow,
        ),
        deviceName: device,
      );
      final items = <ScaleAnomalyItem>[
        item('ep-1', 'open', 'host-b', 5),
        item('ep-2', 'open', 'host-a', 2),
        item('ep-3', 'open', 'host-a', 2),
        item('ep-4', 'closed', 'host-c', 2),
      ];

      await tester.pumpWidget(
        _wrap(ScaleAnomaliesScreen(anomalies: items, now: _syntheticNow)),
      );

      final fractions = _groupFractionsByCount<ScaleAnomalyItem>(tester);
      expect(fractions[2], closeTo(1.0, 1e-9));
      expect(fractions[1], closeTo(0.5, 1e-9));

      String? endedValue() => tester
          .widget<ScaleSummaryRow>(
            find.byWidgetPredicate(
              (w) => w is ScaleSummaryRow && w.title == 'Ended anomalies',
            ),
          )
          .value;
      expect(endedValue(), '1');

      await _searchScalePage(tester, 'host-b');
      expect(endedValue(), '1');

      await _searchScalePage(tester, 'no-such-device');
      expect(find.text('No matches'), findsOneWidget);
      expect(find.text('No open anomalies'), findsNothing);
    });

    testWidgets('bgp bars use the largest group and search shows no matches', (
      tester,
    ) async {
      await _useTallSurface(tester);
      ScaleBgpPeer peer(int octet, String state) => ScaleBgpPeer(
        session: BgpPeerSession(
          peerIp: '192.0.2.$octet',
          routerIp: '198.51.100.$octet',
          peerAsn: 64500 + octet,
          confidence: 'high',
          state: state,
        ),
        routerName: 'rtr-$octet',
      );

      await tester.pumpWidget(
        _wrap(
          ScaleBgpScreen(
            now: _syntheticNow,
            peers: <ScaleBgpPeer>[
              peer(1, 'down'),
              peer(2, 'established'),
              peer(3, 'established'),
              peer(4, 'established'),
            ],
          ),
        ),
      );

      final fractions = _groupFractionsByCount<ScaleBgpPeer>(tester);
      expect(fractions[3], closeTo(1.0, 1e-9));
      expect(fractions[1], closeTo(1 / 3, 1e-9));

      await _searchScalePage(tester, 'no-such-peer');
      expect(find.text('No matches'), findsOneWidget);
      expect(find.text('No BGP sessions reported'), findsNothing);
    });

    testWidgets('events search with no hits says so instead of empty range', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(
          ScaleEventsScreen(
            now: _syntheticNow,
            events: <ScaleEventRecord>[
              ScaleEventRecord(
                event: NetworkEvent(
                  id: 'e-1',
                  logName: 'link_fault',
                  message: 'Core link dropped',
                  deviceHostname: 'rtr-01',
                  time: _syntheticNow.subtract(const Duration(minutes: 5)),
                ),
                severityId: 5,
                count: 1,
              ),
            ],
          ),
        ),
      );

      await _searchScalePage(tester, 'no-such-event');
      expect(find.text('No matches'), findsOneWidget);
      expect(find.textContaining('No events in last'), findsNothing);
    });

    testWidgets('weaknesses search with no hits shows no matches', (
      tester,
    ) async {
      const records = <ScaleWeaknessRecord>[
        ScaleWeaknessRecord(
          assessment: VulnerabilityAssessment(
            cveId: 'CVE-2026-0101',
            status: 'active',
            kev: false,
            deviceUid: 'dev-1',
            severity: 'high',
          ),
          packageName: 'examplelib',
          fixedVersion: '1.2.3',
        ),
      ];

      await tester.pumpWidget(
        _wrap(
          ScaleWeaknessesScreen(
            summary: ScaleWeaknessSummary.fromRecords(records),
            starRocksAvailable: false,
          ),
        ),
      );
      expect(find.text('CVE-2026-0101'), findsOneWidget);

      await _searchScalePage(tester, 'no-such-cve');
      expect(find.text('No matches'), findsOneWidget);
      expect(find.text('CVE-2026-0101'), findsNothing);
    });

    testWidgets('request totals follow the search filter', (tester) async {
      const services = <ScaleServiceStat>[
        ScaleServiceStat(
          serviceName: 'alpha-api',
          requestCount: 2000,
          errorCount: 0,
          p95Ms: 100,
          p99Ms: 200,
        ),
        ScaleServiceStat(
          serviceName: 'beta-api',
          requestCount: 3000,
          errorCount: 60,
          p95Ms: 100,
          p99Ms: 200,
        ),
      ];

      await tester.pumpWidget(
        _wrap(const ScaleRequestsScreen(services: services, minSamples: 1000)),
      );
      expect(find.text('1 service is failing above 1%'), findsOneWidget);

      await _searchScalePage(tester, 'alpha');
      expect(find.text('2,000 requests · 0.0% failed'), findsOneWidget);

      await _searchScalePage(tester, 'no-such-service');
      expect(find.text('No matches'), findsOneWidget);
    });
  });

  group('Scale aggregated groups and zero-hit search', () {
    testWidgets(
      'event groups show their worst severity and sum bucket counts',
      (tester) async {
        await _useTallSurface(tester);
        final events = <Map<String, Object?>>[
          {
            'severity_id': 1,
            'log_name': 'link_fault',
            'device': 'dev-a',
            'events': 200,
          },
          {
            'severity_id': 5,
            'log_name': 'link_fault',
            'device': 'dev-b',
            'events': 100,
          },
        ].map(ScaleEventRecord.fromRow).toList();

        await tester.pumpWidget(
          _wrap(ScaleEventsScreen(events: events, now: _syntheticNow)),
        );

        final group = find.byType(ExpandableScaleGroup<ScaleEventRecord>);
        expect(
          find.descendant(of: group, matching: find.text('Critical')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: group, matching: find.text('Info')),
          findsNothing,
        );

        await tester.tap(group);
        await tester.pumpAndSettle();

        final page = find.byType(ScaleSubGroupPage<ScaleEventRecord>);
        expect(page, findsOneWidget);
        expect(find.text('300 in link_fault'), findsOneWidget);
        expect(find.textContaining('loaded items'), findsNothing);
        expect(
          find.descendant(of: page, matching: find.text('200')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: page, matching: find.text('100')),
          findsOneWidget,
        );
      },
    );

    testWidgets('alerts search with no hits shows no matches', (tester) async {
      final alerts = <AlertRecord>[
        AlertRecord(
          id: 'a-1',
          title: 'Disk space high',
          severity: AlertSeverity.warning,
          status: AlertStatus.pending,
          deviceUid: 'dev-1',
          metricName: 'disk',
          triggeredAt: _syntheticNow.subtract(const Duration(minutes: 30)),
        ),
      ];

      await tester.pumpWidget(
        _wrap(ScaleAlertsScreen(alerts: alerts, now: _syntheticNow)),
      );
      expect(find.text('Open alert groups'), findsOneWidget);

      await _searchScalePage(tester, 'no-such-alert');
      expect(find.text('No matches'), findsOneWidget);
      expect(find.text('Open alert groups'), findsNothing);
    });

    testWidgets('ports search scopes the dark-block note and reports no hits', (
      tester,
    ) async {
      final reading = _syntheticNow.subtract(const Duration(minutes: 3));
      final ports = <ScalePortRecord>[
        ScalePortRecord(
          port: const PortThatMatters(
            deviceId: 'rtr-01',
            interfaceUid: 'wan-1',
            ifName: 'wan-1',
            ifAdminStatus: 1,
            ifOperStatus: 2,
          ),
          ifIndex: 1,
          deviceName: 'edge-rtr-01',
          classifications: const <String>['wan'],
          noticedAt: reading,
        ),
        for (var i = 1; i <= 12; i++)
          ScalePortRecord(
            port: PortThatMatters(
              deviceId: 'sw-01',
              interfaceUid: 'sw01-p$i',
              ifName: 'gi0/$i',
              ifAdminStatus: 1,
              ifOperStatus: 2,
            ),
            ifIndex: i,
            deviceName: 'access-sw-01',
            noticedAt: reading,
          ),
      ];

      await tester.pumpWidget(_wrap(ScalePortsScreen(ports: ports)));
      expect(find.text('12 side by side on access-sw-01'), findsOneWidget);

      await _searchScalePage(tester, 'edge-rtr');
      expect(find.text('12 side by side on access-sw-01'), findsNothing);
      expect(find.text('No matches'), findsNothing);

      await _searchScalePage(tester, 'no-such-port');
      expect(find.text('No matches'), findsOneWidget);
      expect(find.text('No important ports lost link'), findsNothing);
    });
  });

  group('Anomaly evidence loader and centered chart', () {
    test('loads sysmon metric series, falls back from 400, widens to 3h, and computes median usual', () async {
      final center = DateTime.utc(2026, 12, 24, 9, 30);
      final queries = <String>[];
      final item = ScaleAnomalyItem(
        episode: AnomalyEpisode(
          episodeUid: 'ep-cpu-1',
          status: 'open',
          deviceUid: 'sr:srv-synthetic-1',
          metricName: 'cpu.usage_percent',
          metricClass: 'cpu',
          severityId: 5,
          openedAt: center,
        ),
        deviceName: 'srv-synthetic-1',
        metricClass: 'cpu',
        anomalyAt: center,
      );

      final enriched = await loadAnomalyEvidenceWithRunner(
        item,
        runQuery: (query) async {
          queries.add(query);
          if (query.startsWith('in:anomaly_transitions')) {
            throw Exception('transitions unavailable');
          }
          if (query.contains('bucket:5m')) {
            // Simulate HTTP 400 / unsupported bucket query.
            throw Exception('unsupported bucket');
          }
          if (query.contains('time:[2026-12-24T09:00:00Z,')) {
            // Only 1 point in +-30m -> forces widen to +-3h.
            return <Map<String, Object?>>[
              <String, Object?>{
                'timestamp': center.toIso8601String(),
                'value': 87.5,
              },
            ];
          }
          if (query.contains('time:[2026-12-24T06:30:00Z,')) {
            return <Map<String, Object?>>[
              <String, Object?>{
                'bucket': center
                    .subtract(const Duration(hours: 2))
                    .toIso8601String(),
                'avg_value': 12.0,
              },
              <String, Object?>{
                'bucket': center
                    .subtract(const Duration(hours: 1))
                    .toIso8601String(),
                'avg_value': 16.0,
              },
              <String, Object?>{
                'bucket': center
                    .subtract(const Duration(minutes: 20))
                    .toIso8601String(),
                'avg_value': 20.0,
              },
              <String, Object?>{
                'bucket': center.toIso8601String(),
                'avg_value': 88.0,
              },
              <String, Object?>{
                'bucket': center
                    .add(const Duration(minutes: 30))
                    .toIso8601String(),
                'avg_value': 42.0,
              },
            ];
          }
          return const <Map<String, Object?>>[];
        },
      );

      expect(
        queries.any(
          (q) =>
              q.contains('bucket:30s agg:avg') ||
              q.contains('bucket:5m agg:avg'),
        ),
        isTrue,
      );
      expect(enriched.windowHalfSpan, const Duration(hours: 3));
      expect(enriched.series, hasLength(5));
      expect(enriched.unit, '%');
      expect(enriched.currentValue, 88.0);
      // Median of pre-anomaly samples [12, 16, 20] = 16.0.
      expect(enriched.usualValue, 16.0);
    });

    test(
      'prefers transition driftTarget over pre-anomaly median when available',
      () async {
        final center = DateTime.utc(2026, 12, 24, 9, 30);
        final item = ScaleAnomalyItem(
          episode: AnomalyEpisode(
            episodeUid: 'ep-lat-1',
            status: 'open',
            deviceUid: 'sr:rtr-synthetic-2',
            metricName: 'icmp_latency_ms',
            severityId: 4,
            openedAt: center,
          ),
          deviceName: 'rtr-synthetic-2',
          anomalyAt: center,
        );

        final enriched = await loadAnomalyEvidenceWithRunner(
          item,
          runQuery: (query) async {
            if (query.startsWith('in:anomaly_transitions')) {
              return <Map<String, Object?>>[
                <String, Object?>{
                  'episode_uid': 'ep-lat-1',
                  'observed_at': center.toIso8601String(),
                  'sample_value': 120.0,
                  'drift_target': 14.5,
                },
              ];
            }
            if (query.contains('metric_name:"icmp_latency_ms"')) {
              return <Map<String, Object?>>[
                <String, Object?>{
                  'timestamp': center
                      .subtract(const Duration(minutes: 15))
                      .toIso8601String(),
                  'metric_value': 10.0,
                },
                <String, Object?>{
                  'timestamp': center.toIso8601String(),
                  'metric_value': 125.0,
                },
                <String, Object?>{
                  'timestamp': center
                      .add(const Duration(minutes: 10))
                      .toIso8601String(),
                  'metric_value': 60.0,
                },
              ];
            }
            return const <Map<String, Object?>>[];
          },
        );

        expect(enriched.unit, 'ms');
        expect(enriched.usualValue, 14.5);
        expect(enriched.currentValue, 125.0);
        expect(enriched.series, hasLength(3));
      },
    );

    testWidgets(
      'ScaleAnomalyCenteredChart renders single-point series with usual baseline',
      (tester) async {
        final center = DateTime.utc(2026, 12, 24, 9, 30);
        await tester.pumpWidget(
          _wrap(
            Scaffold(
              body: ScaleAnomalyCenteredChart(
                anomalyAt: center,
                windowHalfSpan: const Duration(minutes: 30),
                usualValue: 18.0,
                series: <AnomalyEvidencePoint>[
                  AnomalyEvidencePoint(
                    timestamp: center.subtract(const Duration(minutes: 12)),
                    value: 74.0,
                  ),
                ],
                unit: '%',
              ),
            ),
          ),
        );

        expect(
          find.byKey(const ValueKey<String>('scale_anomaly_centered_chart')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('scale_anomaly_center_marker')),
          findsOneWidget,
        );
      },
    );
  });
}
