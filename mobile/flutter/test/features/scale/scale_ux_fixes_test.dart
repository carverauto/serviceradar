import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/features/scale/scale.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';

Widget _wrap(Widget child) => MaterialApp(
  theme: buildShiftTheme(Brightness.light, TargetPlatform.iOS),
  home: child,
);

void main() {
  final syntheticNow = DateTime.utc(2026, 12, 25, 14, 0);
  const syntheticUuid = 'sr:019a4f8b-1234-4abc-9def-0123456789ab';

  group('Device ID formatting helpers', () {
    test('isRawSrDeviceId identifies full sr:<uuid> values only', () {
      expect(isRawSrDeviceId(syntheticUuid), isTrue);
      expect(isRawSrDeviceId('  $syntheticUuid  '), isTrue);
      expect(isRawSrDeviceId('sr:short'), isFalse);
      expect(isRawSrDeviceId('core-sw-01.example.com'), isFalse);
      expect(isRawSrDeviceId(''), isFalse);
      expect(isRawSrDeviceId(null), isFalse);
    });

    test('formatShortDeviceId compacts sr:<uuid> and bare UUIDs', () {
      expect(formatShortDeviceId(syntheticUuid), 'sr·019a4f8b');
      expect(
        formatShortDeviceId('019a4f8b-1234-4abc-9def-0123456789ab'),
        '019a4f8b',
      );
      expect(
        formatShortDeviceId('edge-rtr-01.example.com'),
        'edge-rtr-01.example.com',
      );
    });

    test('formatDisplayDeviceLabel skips raw sr:<uuid> candidates', () {
      expect(
        formatDisplayDeviceLabel(
          hostname: syntheticUuid,
          displayName: 'core-sw-01.example.com',
          ip: '192.0.2.10',
          deviceUid: syntheticUuid,
        ),
        'core-sw-01.example.com',
      );
      expect(
        formatDisplayDeviceLabel(
          hostname: null,
          displayName: syntheticUuid,
          ip: '198.51.100.5',
          deviceUid: syntheticUuid,
        ),
        '198.51.100.5',
      );
      expect(
        formatDisplayDeviceLabel(
          hostname: null,
          displayName: null,
          ip: null,
          deviceUid: syntheticUuid,
        ),
        'sr·019a4f8b',
      );
      expect(formatDisplayDeviceLabel(), 'Unknown device');
    });

    test('ScaleAnomalyItem and ScaleEventRecord never show raw sr:<uuid>', () {
      final anomaly = ScaleAnomalyItem(
        episode: AnomalyEpisode(
          episodeUid: 'ep-1',
          status: 'open',
          deviceUid: syntheticUuid,
          metricName: 'ifOutOctets',
          ifIndex: 12,
        ),
      );
      expect(anomaly.displayDevice, 'sr·019a4f8b');
      expect(anomaly.secondaryDeviceId, isNull);
      expect(anomaly.displayTitle, 'Outbound traffic · Interface 12');

      final resolvedAnomaly = anomaly.copyWith(
        deviceName: 'core-sw-01.example.com',
      );
      expect(resolvedAnomaly.displayDevice, 'core-sw-01.example.com');
      expect(resolvedAnomaly.secondaryDeviceId, 'sr·019a4f8b');

      final event = ScaleEventRecord.fromRow(const <String, Object?>{
        'severity_id': 4,
        'log_name': 'snmp_trap',
        'device': syntheticUuid,
        'events': 9,
      });
      expect(event.displayDevice, 'sr·019a4f8b');
      final hydratedEvent = event.withDeviceHostname('core-sw-01.example.com');
      expect(hydratedEvent.displayDevice, 'core-sw-01.example.com');
    });
  });

  group('Anomaly interface counter queries and SI formatting', () {
    test(
      'buildAnomalyMetricQueries uses in:snmp_metrics + if_index + agg:rate',
      () {
        final start = syntheticNow.subtract(const Duration(minutes: 30));
        final queries = buildAnomalyMetricQueries(
          deviceUid: syntheticUuid,
          metricClass: 'interface',
          metricName: 'ifOutOctets',
          ifIndex: 12,
          start: start,
          end: syntheticNow,
        );

        expect(queries, isNotEmpty);
        expect(queries.first, startsWith('in:snmp_metrics '));
        expect(queries.first, contains('if_index:12'));
        expect(
          queries.first,
          contains('bucket:1m agg:rate series:metric_name'),
        );
        expect(queries.first, contains('metric_name:"ifOutOctets"'));
        // Never drops if_index filter or mixes all switch interfaces.
        for (final q in queries) {
          expect(q, contains('if_index:12'));
        }
      },
    );

    test('buildAnomalyMetricQueries handles sysmon.network with metric_type + agg:rate', () {
      final start = syntheticNow.subtract(const Duration(minutes: 30));
      final queries = buildAnomalyMetricQueries(
        deviceUid: syntheticUuid,
        metricClass: 'network',
        metricName: 'network.bytes_sent',
        start: start,
        end: syntheticNow,
      );

      expect(queries.first, contains('in:timeseries_metrics'));
      expect(queries.first, contains('metric_type:"sysmon.network"'));
      expect(queries.first, contains('bucket:1m agg:rate series:metric_name'));
    });

    test('sysmon.network evidence stays on the anomalous interface', () async {
      final t0 = syntheticNow.subtract(const Duration(minutes: 3));
      final samples = <String, List<double>>{
        'if_index:2': <double>[100, 100, 100, 100],
        'if_index:3': <double>[900, 900, 900, 900],
      };
      final item = ScaleAnomalyItem(
        episode: AnomalyEpisode(
          episodeUid: '',
          status: 'open',
          deviceUid: syntheticUuid,
          metricName: 'network.bytes_recv',
          metricClass: 'sysmon.network',
          ifIndex: 3,
          severityId: 5,
          openedAt: syntheticNow,
        ),
        anomalyAt: syntheticNow,
      );
      final seen = <String>[];
      final enriched = await loadAnomalyEvidenceWithRunner(
        item,
        tags: const <String, String>{'interface': 'eth1'},
        runQuery: (query) async {
          seen.add(query);
          if (!query.contains('agg:rate')) return const [];
          return <Map<String, Object?>>[
            for (final entry in samples.entries)
              if (!query.contains('if_index:') || query.contains(entry.key))
                for (var i = 0; i < entry.value.length; i++)
                  <String, Object?>{
                    'timestamp': t0.add(Duration(minutes: i)).toIso8601String(),
                    'value': entry.value[i],
                  },
          ];
        },
      );

      expect(enriched.series.map((p) => p.value).toSet(), <double>{900});
      final metricQueries = seen.where((q) => q.contains('network.bytes_recv'));
      expect(metricQueries, isNotEmpty);
      for (final q in metricQueries) {
        expect(q, contains('if_index:3'));
        expect(q, contains('tags.interface:"eth1"'));
      }
    });

    test('parseAnomalyMetricSeries derives per-second rates from raw counter samples', () {
      final t0 = DateTime.utc(2026, 12, 25, 13, 0);
      Map<String, Object?> row(int seconds, double value) => <String, Object?>{
        'timestamp': t0.add(Duration(seconds: seconds)).toIso8601String(),
        'value': value,
      };
      final rows = <Map<String, Object?>>[
        row(0, 1000),
        row(60, 1600), // +600 B over 60 s = 10 B/s
        row(120, 400), // counter reset: interval skipped
        row(180, 1600), // +1200 B over 60 s = 20 B/s
      ];

      final octets = parseAnomalyMetricSeries(
        rows,
        metricName: 'ifOutOctets',
        rawSamples: true,
      );
      expect(octets.map((p) => p.value).toList(), <double>[10, 20]);
      expect(octets.map((p) => p.timestamp).toList(), <DateTime>[
        t0.add(const Duration(seconds: 60)),
        t0.add(const Duration(seconds: 180)),
      ]);

      final packets = parseAnomalyMetricSeries(
        rows,
        metricName: 'ifHCInUcastPkts',
        rawSamples: true,
      );
      expect(packets.map((p) => p.value).toList(), <double>[10, 20]);

      final errors = parseAnomalyMetricSeries(
        rows,
        metricName: 'ifInErrors',
        rawSamples: true,
      );
      expect(errors.map((p) => p.value).toList(), <double>[10, 20]);

      final aggregatedRates = parseAnomalyMetricSeries(
        rows,
        metricName: 'ifOutOctets',
      );
      expect(aggregatedRates.map((p) => p.value).toList(), <double>[
        1000,
        1600,
        400,
        1600,
      ]);

      final gauge = parseAnomalyMetricSeries(
        rows,
        metricName: 'temperature',
        rawSamples: true,
      );
      expect(gauge, hasLength(4));
    });

    test('loadAnomalyEvidenceWithRunner converts raw interface counter fallback to rates', () async {
      final t0 = syntheticNow.subtract(const Duration(minutes: 2));
      final item = ScaleAnomalyItem(
        episode: AnomalyEpisode(
          episodeUid: '',
          status: 'open',
          deviceUid: syntheticUuid,
          metricName: 'ifOutOctets',
          metricClass: 'interface',
          ifIndex: 7,
          severityId: 5,
          openedAt: syntheticNow,
        ),
        anomalyAt: syntheticNow,
      );
      final enriched = await loadAnomalyEvidenceWithRunner(
        item,
        runQuery: (query) async {
          if (query.contains('agg:rate')) return const <Map<String, Object?>>[];
          return <Map<String, Object?>>[
            for (var i = 0; i < 4; i++)
              <String, Object?>{
                'timestamp': t0.add(Duration(minutes: i)).toIso8601String(),
                'value': 1000.0 + 600.0 * i,
              },
          ];
        },
      );
      expect(enriched.series.map((p) => p.value).toList(), <double>[
        10,
        10,
        10,
      ]);
    });

    test('inferAnomalyUnit and formatAnomalyValue use compact SI scaling', () {
      expect(inferAnomalyUnit(metricName: 'ifOutOctets'), 'B/s');
      expect(inferAnomalyUnit(metricName: 'network.bytes_recv'), 'B/s');
      expect(inferAnomalyUnit(metricName: 'ifHCInUcastPkts'), 'pkt/s');
      expect(inferAnomalyUnit(metricName: 'cpu.usage_percent'), '%');
      expect(inferAnomalyUnit(metricName: 'icmp_latency_ms'), 'ms');

      expect(formatAnomalyValue(14200000, unit: 'B/s'), '14.2 MB/s');
      expect(formatAnomalyValue(480000, unit: 'B/s'), '480 KB/s');
      expect(formatAnomalyValue(2500000000, unit: 'bps'), '2.5 Gbps');
      expect(formatAnomalyValue(1400, unit: 'pkt/s'), '1.4k pkt/s');
      expect(formatAnomalyValue(84.2, unit: '%'), '84.2%');
      expect(formatAnomalyValue(1250000), '1.3M');
    });

    testWidgets(
      'ScaleAnomalyDetailScreen displays human title, SI bars, and tappable device row',
      (tester) async {
        final openedDevices = <String>[];
        final item = ScaleAnomalyItem(
          episode: AnomalyEpisode(
            episodeUid: 'ep-if-1',
            status: 'open',
            deviceUid: syntheticUuid,
            metricName: 'ifOutOctets',
            metricClass: 'interface',
            ifIndex: 24,
            severityId: 5,
            openedAt: syntheticNow.subtract(const Duration(minutes: 10)),
          ),
          deviceName: 'core-sw-01.example.com',
          currentValue: 14200000,
          usualValue: 480000,
          unit: 'B/s',
          series: <AnomalyEvidencePoint>[
            AnomalyEvidencePoint(
              timestamp: syntheticNow.subtract(const Duration(minutes: 25)),
              value: 450000,
            ),
            AnomalyEvidencePoint(
              timestamp: syntheticNow.subtract(const Duration(minutes: 10)),
              value: 14200000,
            ),
            AnomalyEvidencePoint(
              timestamp: syntheticNow.subtract(const Duration(minutes: 2)),
              value: 3200000,
            ),
          ],
        );

        await tester.pumpWidget(
          _wrap(
            ScaleAnomalyDetailScreen(
              item: item,
              now: syntheticNow,
              onOpenDevice: openedDevices.add,
            ),
          ),
        );

        expect(find.text('Outbound traffic · Interface 24'), findsOneWidget);
        expect(find.text('14.2 MB/s'), findsOneWidget);
        expect(find.text('480 KB/s'), findsOneWidget);
        expect(find.textContaining('window ends'), findsNothing);

        final scrollable = find.byType(Scrollable).first;
        final deviceRow = find.byKey(
          const ValueKey<String>('anomaly_detail_device_row'),
        );
        await tester.scrollUntilVisible(deviceRow, 120, scrollable: scrollable);
        expect(find.text('sr·019a4f8b'), findsOneWidget);
        await tester.scrollUntilVisible(
          find.text('ifIndex 24'),
          120,
          scrollable: scrollable,
        );
        expect(find.text('ifOutOctets'), findsOneWidget);
        expect(find.text('ifIndex 24'), findsOneWidget);

        await tester.scrollUntilVisible(
          deviceRow,
          -120,
          scrollable: scrollable,
        );
        await tester.ensureVisible(deviceRow);
        await tester.pumpAndSettle();
        await tester.tap(deviceRow);
        await tester.pumpAndSettle();
        expect(openedDevices, <String>[syntheticUuid]);
      },
    );
  });

  group('EventDetailScreen and ScaleEventsScreen navigation', () {
    testWidgets(
      'EventDetailScreen hydrates full event + hostname and renders metadata & JSON',
      (tester) async {
        final openedDevices = <String>[];
        var viewAllTapped = 0;

        await tester.pumpWidget(
          _wrap(
            EventDetailScreen(
              id: '019a4f8b-9999-4abc-8def-111122223333',
              title: 'Link down detected on uplink port 24 with repeated flaps',
              severity: 'warning',
              timestamp: syntheticNow.subtract(const Duration(minutes: 12)),
              source: syntheticUuid,
              deviceUid: syntheticUuid,
              now: syntheticNow,
              loadFullEvent: (id) async => <String, Object?>{
                'id': id,
                'severity_id': 4,
                'log_name': 'snmp_trap',
                'category_name': 'Network Activity',
                'activity_name': 'Interface Down',
                'status': 'open',
                'custom_code': 'LINK_FLAP',
                'unmapped': <String, Object?>{
                  'if_index': 24,
                  'peer_ip': '203.0.113.4',
                },
              },
              resolveDeviceHostname: (uid) async => 'dist-sw-02.example.com',
              onOpenDevice: openedDevices.add,
              onViewAllEvents: () => viewAllTapped++,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.text('Link down detected on uplink port 24 with repeated flaps'),
          findsOneWidget,
        );
        expect(find.text('dist-sw-02.example.com'), findsOneWidget);
        expect(find.text('sr·019a4f8b'), findsWidgets);
        expect(find.text(syntheticUuid), findsNothing);
        expect(find.text('snmp_trap'), findsOneWidget);
        expect(find.text('Network Activity'), findsOneWidget);

        final listFinder = find.byType(ListView);
        await tester.drag(listFinder, const Offset(0, -300));
        await tester.pumpAndSettle();
        expect(find.text('LINK_FLAP'), findsOneWidget);

        await tester.drag(listFinder, const Offset(0, -300));
        await tester.pumpAndSettle();
        final payloadToggle = find.byKey(
          const ValueKey<String>('event_detail_payload_toggle'),
        );
        expect(payloadToggle, findsOneWidget);
        // Collapsed by default so raw JSON is not noisy.
        expect(
          find.byKey(const ValueKey<String>('event_detail_json_card')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey<String>('event_detail_copy_json_button')),
          findsNothing,
        );

        await tester.ensureVisible(payloadToggle);
        await tester.pumpAndSettle();
        await tester.tap(payloadToggle);
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey<String>('event_detail_copy_json_button')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('event_detail_json_card')),
          findsOneWidget,
        );

        await tester.drag(listFinder, const Offset(0, 600));
        await tester.pumpAndSettle();
        await tester.ensureVisible(
          find.byKey(const ValueKey<String>('event_detail_device_card')),
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey<String>('event_detail_device_card')),
        );
        expect(openedDevices, <String>[syntheticUuid]);

        await tester.drag(listFinder, const Offset(0, -900));
        await tester.pumpAndSettle();
        final viewAll = find.byKey(
          const ValueKey<String>('event_detail_view_all_button'),
        );
        await tester.ensureVisible(viewAll);
        await tester.pumpAndSettle();
        await tester.tap(viewAll);
        expect(viewAllTapped, 1);
      },
    );

    testWidgets(
      'ScaleEventsScreen opens EventDetailScreen for non-aggregated rows',
      (tester) async {
        final rawEvent = ScaleEventRecord.fromRow(<String, Object?>{
          'id': 'ev-raw-1',
          'message': 'BGP session reset from peer',
          'severity': 'high',
          'severity_id': 4,
          'log_name': 'bgp_monitor',
          'device_uid': syntheticUuid,
          'time': syntheticNow
              .subtract(const Duration(minutes: 5))
              .toIso8601String(),
        });

        await tester.pumpWidget(
          _wrap(
            ScaleEventsScreen(
              events: <ScaleEventRecord>[rawEvent],
              now: syntheticNow,
            ),
          ),
        );

        await tester.tap(find.text('bgp_monitor'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('BGP session reset from peer'));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey<String>('event_detail_screen')),
          findsOneWidget,
        );
        expect(find.text('sr·019a4f8b'), findsOneWidget);
        expect(find.text('bgp_monitor'), findsOneWidget);
      },
    );
  });
}
