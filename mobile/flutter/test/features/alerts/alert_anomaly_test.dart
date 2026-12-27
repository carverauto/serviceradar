import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/features/alerts/alert_anomaly_section.dart';
import 'package:serviceradar_mobile/features/alerts/alert_detail_screen.dart';
import 'package:serviceradar_mobile/features/scale/scale_anomaly_detail.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';

class _FixedClock implements Clock {
  _FixedClock(this.value);
  final DateTime value;
  @override
  DateTime now() => value;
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

String _hex(String value) =>
    utf8.encode(value).map((b) => b.toRadixString(16).padLeft(2, '0')).join();

Widget _wrapApp(Widget child, {required DateTime now}) {
  return ProviderScope(
    overrides: [
      clockProvider.overrideWithValue(_FixedClock(now)),
      alertsControllerProvider.overrideWith(
        () => _SeededAlertsController(const AlertsState()),
      ),
    ],
    child: MaterialApp(
      theme: buildShiftTheme(Brightness.light, TargetPlatform.iOS),
      home: MediaQuery(
        data: const MediaQueryData(
          size: Size(390, 844),
          disableAnimations: true,
        ),
        child: child,
      ),
    ),
  );
}

void main() {
  final baseNow = DateTime.utc(2026, 12, 25, 16, 0);
  const syntheticUuid = 'sr:019b1111-2222-4333-8444-555566667777';

  final snmpColonKey = <String>[
    'v2',
    'partition=${_hex('lab')}',
    'class=${_hex('snmp')}',
    'family=${_hex('interface')}',
    'identity=${_hex(syntheticUuid)}',
    'metric=${_hex('ifOutOctets')}',
    'if_index=${_hex('24')}',
    'tag_${_hex('if_name')}=${_hex('eth0')}',
  ].join(':');

  final diskPipeKey = <String>[
    'v2',
    'class=${_hex('sysmon')}',
    'family=${_hex('disk')}',
    'hint=${_hex('app-node-01.example.com')}',
    'metric=${_hex('disk.used_percent')}',
    'tag_${_hex('mount_point')}=${_hex('/var/lib')}',
    'tag_${_hex('core_id')}=${_hex('4')}',
    'tag_${_hex('sensor_name')}=${_hex('nvme0')}',
  ].join('|');

  group('AlertRecord nested metadata and eventId', () {
    test('preserves rawMetadata, metadata strings, and eventId fallback', () {
      final record = AlertRecord.fromJson(<String, Object?>{
        'id': 'al-meta-1',
        'title': 'Anomaly detected on uplink',
        'severity': 'critical',
        'status': 'pending',
        'device_uid': syntheticUuid,
        'triggered_at': baseNow.toIso8601String(),
        'metadata': <String, Object?>{
          'event_id': 'ev-meta-42',
          'group_values': <String, Object?>{
            'anomaly.series_key': snmpColonKey,
            'anomaly.episode_uid': 'ep-42',
          },
          'score': 9.4,
        },
      });

      expect(record.eventId, 'ev-meta-42');
      expect(record.metadata['event_id'], 'ev-meta-42');
      expect(
        asJsonMap(record.rawMetadata['group_values'])?['anomaly.series_key'],
        snmpColonKey,
      );
      expect(record.rawMetadata['score'], 9.4);

      final explicitEventId = AlertRecord.fromJson(<String, Object?>{
        'id': 'al-meta-2',
        'title': 'Explicit event id',
        'severity': 'warning',
        'status': 'pending',
        'event_id': 'ev-top-1',
        'metadata': <String, Object?>{'event_id': 'ev-meta-99'},
      });
      expect(explicitEventId.eventId, 'ev-top-1');
    });
  });

  group('DecodedAnomalySeriesKey', () {
    test('decodes v2: series key with hex components and tag_* entries', () {
      final decoded = DecodedAnomalySeriesKey.decode(snmpColonKey);
      expect(decoded, isNotNull);
      expect(decoded!.metric, 'ifOutOctets');
      expect(decoded.metricClass, 'snmp/interface');
      expect(decoded.ifIndex, 24);
      expect(decoded.identity, syntheticUuid);
      expect(decoded.tags['if_name'], 'eth0');
      expect(decoded.interfaceLabel, 'eth0 (ifIndex 24)');
      expect(decoded.displaySummary, contains('snmp/interface'));
      expect(decoded.displaySummary, contains('metric ifOutOctets'));
      expect(decoded.displaySummary, contains('ifIndex 24'));
      expect(decoded.displaySummary, contains('if_name=eth0'));
    });

    test('decodes v2| series key and convenience getters', () {
      final decoded = DecodedAnomalySeriesKey.decode(diskPipeKey);
      expect(decoded, isNotNull);
      expect(decoded!.metric, 'disk.used_percent');
      expect(decoded.metricClass, 'sysmon/disk');
      expect(decoded.ifIndex, isNull);
      expect(decoded.identity, 'app-node-01.example.com');
      expect(decoded.mountPoint, '/var/lib');
      expect(decoded.coreId, '4');
      expect(decoded.sensorName, 'nvme0');
      expect(
        decoded.displaySummary,
        contains('core_id=4 | mount_point=/var/lib'),
      );
    });

    test('returns null for non-v2 or empty keys and falls back on bad hex', () {
      expect(DecodedAnomalySeriesKey.decode(null), isNull);
      expect(DecodedAnomalySeriesKey.decode(''), isNull);
      expect(DecodedAnomalySeriesKey.decode('partition:agent:cpu0'), isNull);
      expect(DecodedAnomalySeriesKey.decode('v2:not-a-kv-pair'), isNull);

      final oddHex = DecodedAnomalySeriesKey.decode('v2:metric=abc');
      expect(oddHex, isNotNull);
      expect(oddHex!.metric, 'abc');

      final invalidUtf8Hex = DecodedAnomalySeriesKey.decode('v2:metric=fffe');
      expect(invalidUtf8Hex, isNotNull);
      expect(invalidUtf8Hex!.metric, 'fffe');
    });
  });

  group('extractAlertAnomalyContext', () {
    test('extracts series key from metadata.group_values', () {
      final alert = AlertRecord.fromJson(<String, Object?>{
        'id': 'al-anom-1',
        'title': 'Outbound traffic spike',
        'severity': 'critical',
        'status': 'pending',
        'device_uid': syntheticUuid,
        'metric_value': 14200000,
        'threshold_value': 2100000,
        'triggered_at': baseNow.toIso8601String(),
        'metadata': <String, Object?>{
          'group_values': <String, Object?>{
            'anomaly.series_key': snmpColonKey,
            'anomaly.episode_uid': 'ep-snmp-1',
          },
          'score': 8.2,
        },
      });

      final ctx = extractAlertAnomalyContext(alert);
      expect(ctx, isNotNull);
      expect(ctx!.seriesKey, snmpColonKey);
      expect(ctx.metricName, 'ifOutOctets');
      expect(ctx.metricClass, 'snmp/interface');
      expect(ctx.ifIndex, 24);
      expect(ctx.episodeUid, 'ep-snmp-1');
      expect(ctx.displayTitle, 'Outbound traffic · Interface 24');
      expect(ctx.detailSubtitle, contains('ifOutOctets'));
      expect(ctx.detailSubtitle, contains('eth0'));
      expect(ctx.detailSubtitle, contains('score 8.2'));

      final item = ctx.toScaleAnomalyItem(
        resolvedDeviceName: 'core-sw-01.example.com',
      );
      expect(item.episode.ifIndex, 24);
      expect(item.episode.metricName, 'ifOutOctets');
      expect(item.episode.metricClass, 'snmp/interface');
      expect(item.episode.episodeUid, 'ep-snmp-1');
      expect(item.currentValue, 14200000);
      expect(item.usualValue, 2100000);
      expect(item.unit, 'B/s');
      expect(item.deviceName, 'core-sw-01.example.com');
    });

    test('extracts series key from incident_diagnostics.group_values', () {
      final alert = AlertRecord.fromJson(<String, Object?>{
        'id': 'al-anom-2',
        'title': 'Disk saturation',
        'severity': 'warning',
        'status': 'pending',
        'source_type': 'anomaly_episode',
        'source_id': 'ep-disk-9',
        'triggered_at': baseNow.toIso8601String(),
        'metadata': <String, Object?>{
          'incident_diagnostics': <String, Object?>{
            'group_values': <String, Object?>{
              'anomaly.series_key': diskPipeKey,
              'device': 'app-node-01.example.com',
            },
          },
        },
      });

      final ctx = extractAlertAnomalyContext(alert);
      expect(ctx, isNotNull);
      expect(ctx!.seriesKey, diskPipeKey);
      expect(ctx.deviceUid, 'app-node-01.example.com');
      expect(ctx.metricName, 'disk.used_percent');
      expect(ctx.episodeUid, 'ep-disk-9');
      expect(ctx.tags['mount_point'], '/var/lib');
      expect(ctx.displayTitle, 'Disk usage · /var/lib');
    });

    test(
      'ignores threshold alerts and plain alerts without anomaly evidence',
      () {
        final metricAlert = AlertRecord(
          id: 'al-metric-1',
          title: 'High CPU on web-01',
          severity: AlertSeverity.warning,
          status: AlertStatus.pending,
          deviceUid: 'web-01.example.com',
          metricName: 'cpu.usage_percent',
          metricValue: 94.5,
          thresholdValue: 80.0,
          triggeredAt: baseNow,
        );
        expect(extractAlertAnomalyContext(metricAlert), isNull);

        final plainAlert = AlertRecord(
          id: 'al-plain-1',
          title: 'Link down on core-sw-01',
          severity: AlertSeverity.critical,
          status: AlertStatus.pending,
          deviceUid: syntheticUuid,
          triggeredAt: baseNow,
        );
        expect(extractAlertAnomalyContext(plainAlert), isNull);
      },
    );
  });

  group('buildAnomalyMetricQueries tags & resolveAlertAnomalyDeviceUid', () {
    test('scopes disk.used_percent to mount_point and never drops it', () {
      final queries = buildAnomalyMetricQueries(
        deviceUid: syntheticUuid,
        metricClass: 'sysmon/disk',
        metricName: 'disk.used_percent',
        tags: const <String, String>{'mount_point': '/var/lib'},
        start: baseNow.subtract(const Duration(minutes: 30)),
        end: baseNow,
      );
      expect(queries, isNotEmpty);
      for (final q in queries) {
        expect(q, contains('tags.mount_point:"/var/lib"'));
      }
    });

    test('every candidate keeps the requested metric name and tags', () {
      final queries = buildAnomalyMetricQueries(
        deviceUid: syntheticUuid,
        metricClass: 'sysmon/memory',
        metricName: 'memory.used_percent',
        tags: const <String, String>{'zone': 'z1'},
        start: baseNow.subtract(const Duration(minutes: 30)),
        end: baseNow,
      );
      expect(queries, isNotEmpty);
      for (final q in queries) {
        expect(q, contains('metric_name:"memory.used_percent"'));
        expect(q, contains('tags.zone:"z1"'));
      }

      final interfaceQueries = buildAnomalyMetricQueries(
        deviceUid: syntheticUuid,
        metricClass: 'snmp',
        metricName: 'ifInErrors',
        ifIndex: 3,
        start: baseNow.subtract(const Duration(minutes: 30)),
        end: baseNow,
      );
      expect(interfaceQueries, isNotEmpty);
      for (final q in interfaceQueries) {
        expect(q, contains('device_id:"$syntheticUuid"'));
        expect(q, contains('metric_name:"ifInErrors"'));
        expect(q, contains('if_index:3'));
      }
    });

    test('queries the episode metric instead of the class default', () {
      final queries = buildAnomalyMetricQueries(
        deviceUid: syntheticUuid,
        metricClass: 'sysmon.disk',
        metricName: 'disk.inodes_used_percent',
        tags: const <String, String>{'mount_point': '/srv'},
        start: baseNow.subtract(const Duration(minutes: 30)),
        end: baseNow,
      );
      expect(queries, isNotEmpty);
      for (final q in queries) {
        expect(q, contains('metric_type:"sysmon.disk"'));
        expect(q, contains('metric_name:"disk.inodes_used_percent"'));
        expect(q, isNot(contains('metric_name:"disk.used_percent"')));
        expect(q, contains('tags.mount_point:"/srv"'));
      }

      final defaulted = buildAnomalyMetricQueries(
        deviceUid: syntheticUuid,
        metricClass: 'sysmon.disk',
        start: baseNow.subtract(const Duration(minutes: 30)),
        end: baseNow,
      );
      expect(defaulted, isNotEmpty);
      for (final q in defaulted) {
        expect(q, contains('metric_name:"disk.used_percent"'));
      }

      final network = buildAnomalyMetricQueries(
        deviceUid: syntheticUuid,
        metricClass: 'sysmon.network',
        metricName: 'network.bytes_recv',
        ifIndex: 2,
        start: baseNow.subtract(const Duration(minutes: 30)),
        end: baseNow,
      );
      expect(network, isNotEmpty);
      for (final q in network) {
        expect(q, contains('metric_type:"sysmon.network"'));
        expect(q, contains('if_index:2'));
      }
    });

    test('resolves non-sr hostname when SRQL returns a single match', () async {
      final ctx = AlertAnomalyContext(
        alert: AlertRecord(
          id: 'al-host-1',
          title: 'CPU anomaly',
          severity: AlertSeverity.warning,
          status: AlertStatus.pending,
        ),
        deviceUid: 'web-01.example.com',
        reportingAgent: 'agent-west-1',
      );
      String? captured;
      final resolved = await resolveAlertAnomalyDeviceUid((query) async {
        captured = query;
        return <Map<String, Object?>>[
          <String, Object?>{'uid': syntheticUuid},
        ];
      }, ctx);
      expect(
        captured,
        'in:devices hostname:"web-01.example.com" agent_id:"agent-west-1" limit:2',
      );
      expect(resolved, syntheticUuid);
    });
  });

  group('AlertDetailScreen triggering anomaly UI', () {
    testWidgets(
      'renders Triggering anomaly section, chart, SI comparison, and resolved hostname',
      (tester) async {
        final alert = AlertRecord.fromJson(<String, Object?>{
          'id': 'al-ui-1',
          'title': 'Anomaly on uplink port',
          'severity': 'critical',
          'status': 'pending',
          'device_uid': syntheticUuid,
          'metric_value': 14200000,
          'threshold_value': 2100000,
          'triggered_at': baseNow.toIso8601String(),
          'metadata': <String, Object?>{
            'group_values': <String, Object?>{
              'anomaly.series_key': snmpColonKey,
              'anomaly.episode_uid': 'ep-ui-1',
            },
          },
        });

        final gate = Completer<ScaleAnomalyItem?>();

        await tester.pumpWidget(
          _wrapApp(
            AlertDetailScreen(
              alertId: alert.id,
              initialAlert: alert,
              devicePresenceOverride: DevicePresence.online,
              resolveDeviceHostname: (uid) async => 'core-sw-01.example.com',
              loadAnomalyChart: (_, _) => gate.future,
            ),
            now: baseNow,
          ),
        );
        await tester.pump();

        // While loading, skeleton shows without blocking header/Acknowledge.
        expect(find.text('Triggering anomaly'), findsOneWidget);
        expect(find.text('Outbound traffic · Interface 24'), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('alert_anomaly_loading')),
          findsOneWidget,
        );
        expect(find.text('Acknowledge'), findsOneWidget);
        expect(
          find.byKey(
            const ValueKey<String>('alert_detail_diagnostic_timeline'),
          ),
          findsNothing,
        );

        // Complete anomaly chart load.
        gate.complete(
          ScaleAnomalyItem(
            episode: AnomalyEpisode(
              episodeUid: 'ep-ui-1',
              status: 'open',
              deviceUid: syntheticUuid,
              metricName: 'ifOutOctets',
              metricClass: 'snmp/interface',
              ifIndex: 24,
              openedAt: baseNow,
            ),
            deviceName: 'core-sw-01.example.com',
            currentValue: 14200000,
            usualValue: 2100000,
            unit: 'B/s',
            anomalyAt: baseNow,
            series: <AnomalyEvidencePoint>[
              AnomalyEvidencePoint(
                timestamp: baseNow.subtract(const Duration(minutes: 20)),
                value: 2000000,
              ),
              AnomalyEvidencePoint(timestamp: baseNow, value: 14200000),
              AnomalyEvidencePoint(
                timestamp: baseNow.add(const Duration(minutes: 15)),
                value: 3500000,
              ),
            ],
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Now vs usual'), findsOneWidget);
        expect(find.text('14.2 MB/s'), findsOneWidget);
        expect(find.text('2.1 MB/s'), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('scale_anomaly_centered_chart')),
          findsOneWidget,
        );

        // Scroll to affected device row and verify resolved hostname (no raw sr:<uuid>).
        final deviceRow = find.byKey(
          const ValueKey<String>('alert_detail_device_row'),
        );
        await tester.scrollUntilVisible(
          deviceRow,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        expect(find.text('core-sw-01.example.com'), findsOneWidget);
        expect(find.text('Online · sr·019b1111'), findsOneWidget);
        expect(find.text(syntheticUuid), findsNothing);
      },
    );

    testWidgets(
      'shows concise empty note and compacted sr ID when no samples return',
      (tester) async {
        final alert = AlertRecord.fromJson(<String, Object?>{
          'id': 'al-empty-1',
          'title': 'Anomaly with missing history',
          'severity': 'warning',
          'status': 'pending',
          'device_uid': syntheticUuid,
          'metric_value': 14200000,
          'threshold_value': 2100000,
          'triggered_at': baseNow.toIso8601String(),
          'metadata': <String, Object?>{
            'group_values': <String, Object?>{
              'anomaly.series_key': snmpColonKey,
            },
          },
        });

        await tester.pumpWidget(
          _wrapApp(
            AlertDetailScreen(
              alertId: alert.id,
              initialAlert: alert,
              devicePresenceOverride: DevicePresence.online,
              loadAnomalyChart: (_, ctx) async => ctx.toScaleAnomalyItem(),
            ),
            now: baseNow,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Triggering anomaly'), findsOneWidget);
        expect(find.text('Outbound traffic · Interface 24'), findsOneWidget);
        expect(
          find.text('No measurement history returned for this window'),
          findsOneWidget,
        );
        expect(find.text('14.2 MB/s'), findsOneWidget);
        expect(find.text('2.1 MB/s'), findsOneWidget);
        expect(find.text('sr·019b1111'), findsOneWidget);
        expect(find.text(syntheticUuid), findsNothing);
      },
    );
  });
}
