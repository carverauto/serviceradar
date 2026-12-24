import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/core/models/alert.dart';
import 'package:serviceradar_mobile/core/models/scale_models.dart';
import 'package:serviceradar_mobile/features/scale/scale.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';

Widget _wrap(Widget child) {
  return MaterialApp(
    theme: buildShiftTheme(Brightness.light, TargetPlatform.iOS),
    home: child,
  );
}

final DateTime _syntheticNow = DateTime.utc(2026, 12, 24, 10, 0);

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
            metricName: 'cpu',
            severity: 'critical',
            title: 'CPU surge',
            firstSeenAt: center,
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
            metricName: 'memory',
            severity: 'warning',
            title: 'Memory rise',
            firstSeenAt: center,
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
      await tester.tap(find.text('CPU surge'));
      await tester.pumpAndSettle();
      expect(find.byType(AppBar), findsNothing);
      expect(find.byType(ScaleTopBar), findsOneWidget);

      final chartRect = tester.getRect(
        find.byKey(const ValueKey<String>('scale_anomaly_centered_chart')),
      );
      final markerRect = tester.getRect(
        find.byKey(const ValueKey<String>('scale_anomaly_center_marker')),
      );
      expect(markerRect.center.dx, closeTo(chartRect.center.dx, 1.5));
      expect(find.text('Now'), findsOneWidget);
      expect(find.text('Usual'), findsOneWidget);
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
            deviceName: 'srv-01',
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
            deviceName: 'srv-01',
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
            deviceName: 'srv-02',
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
            deviceName: 'srv-02',
          ),
        ];

        await tester.pumpWidget(
          _wrap(
            const ScaleWeaknessesScreen(
              assessments: assessments,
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
}
