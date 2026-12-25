import 'package:flutter_test/flutter_test.dart';
import 'package:serviceradar_mobile/core/models/models.dart';

void main() {
  group('Domain model invariants', () {
    test('SrqlResult keys CNPG single-column scalar rows by the column', () {
      final result = SrqlResult.fromJson(<String, Object?>{
        'results': <Object?>[400],
        'schema': <String, Object?>{
          'columns': <String>['devices'],
        },
      });
      expect(result.results, <Map<String, Object?>>[
        <String, Object?>{'devices': 400},
      ]);
    });

    test('SrqlResult drops scalar rows when columns are not one name', () {
      final result = SrqlResult.fromJson(<String, Object?>{
        'results': <Object?>[400],
        'schema': <String, Object?>{
          'columns': <String>['a', 'b'],
        },
      });
      expect(result.results, isEmpty);
    });

    test('BgpPeerSession checks confidence before state', () {
      const lowConfDown = BgpPeerSession(
        peerIp: '192.0.2.1',
        routerIp: '192.0.2.2',
        confidence: 'low',
        state: 'peer_down',
      );
      expect(lowConfDown.assessment, BgpPeerAssessment.unverified);

      const unknownConfUp = BgpPeerSession(
        peerIp: '192.0.2.1',
        routerIp: '192.0.2.2',
        confidence: 'unknown',
        state: 'peer_up',
      );
      expect(unknownConfUp.assessment, BgpPeerAssessment.unverified);

      const staleConfDown = BgpPeerSession(
        peerIp: '192.0.2.1',
        routerIp: '192.0.2.2',
        confidence: 'STALE',
        state: 'peer_down',
      );
      expect(staleConfDown.assessment, BgpPeerAssessment.unverified);

      const highConfDown = BgpPeerSession(
        peerIp: '192.0.2.1',
        routerIp: '192.0.2.2',
        confidence: 'high',
        state: 'peer_down',
      );
      expect(highConfDown.assessment, BgpPeerAssessment.down);
    });

    test(
      'AlertRecord severity ordering, open includes acked, >24h exclusion',
      () {
        final now = DateTime.utc(2026, 6, 12, 12);
        final severities = [
          AlertSeverity.info,
          AlertSeverity.critical,
          AlertSeverity.warning,
          AlertSeverity.emergency,
        ]..sort();
        expect(severities, [
          AlertSeverity.emergency,
          AlertSeverity.critical,
          AlertSeverity.warning,
          AlertSeverity.info,
        ]);

        expect(AlertStatus.acknowledged.isOpen, isTrue);

        final freshCritical = AlertRecord(
          id: '1',
          title: 'Fresh',
          severity: AlertSeverity.critical,
          status: AlertStatus.pending,
          triggeredAt: now.subtract(const Duration(hours: 23)),
        );
        final staleCritical = AlertRecord(
          id: '2',
          title: 'Stale',
          severity: AlertSeverity.critical,
          status: AlertStatus.pending,
          triggeredAt: now.subtract(const Duration(hours: 25)),
        );
        expect(freshCritical.triggersHomeRed(now), isTrue);
        expect(staleCritical.triggersHomeRed(now), isFalse);
      },
    );

    test('sanitizes web_path and deduplicates columns & variables', () {
      expect(sanitizeWebPath('/dashboard/ok?a=1%20b'), '/dashboard/ok?a=1%20b');
      expect(sanitizeWebPath('/bad%ZZpath'), isNull);
      expect(sanitizeWebPath('//evil.example.com'), isNull);

      final table = TablePanelData.fromJson({
        'kind': 'table',
        'columns': [
          {'key': 'name', 'label': 'First', 'type': 'string'},
          {'key': 'name', 'label': 'Second', 'type': 'string'},
        ],
        'rows': [
          ['a', 'b'],
        ],
      });
      expect(table.columns.length, 1);
      expect(table.columns.first.label, 'First');
      expect(table.rows.first, ['a']);

      final detail = DashboardDetail.fromJson({
        'id': 'd1',
        'title': 'Demo',
        'variables': [
          {'name': 'site', 'label': 'Site 1', 'default': 'SITE01'},
          {'name': 'site', 'label': 'Site 2', 'default': 'SITE02'},
        ],
      });
      expect(detail.variables.length, 1);
      expect(detail.variables.first.defaultValue, 'SITE01');

      final unknown = PanelData.fromJson({'kind': 'future_chart'});
      expect(unknown, isA<UnsupportedPanelData>());
    });

    test(
      'DeviceRecord marks >30d offline devices via availability_changed_at',
      () {
        final now = DateTime.utc(2026, 6, 12, 12);
        final stale = DeviceRecord(
          uid: 'd1',
          availabilityState: 'unavailable',
          availabilityChangedAt: now.subtract(const Duration(days: 31)),
        );
        final recent = DeviceRecord(
          uid: 'd2',
          availabilityState: 'unavailable',
          availabilityChangedAt: now.subtract(const Duration(days: 5)),
        );
        expect(stale.presenceAt(now), DevicePresence.notSeenOver30Days);
        expect(recent.presenceAt(now), DevicePresence.offline);
      },
    );

    test('parses DashboardPanelDef section and trims empty values', () {
      final tagged = DashboardPanelDef.fromJson({
        'id': 'p1',
        'title': 'Core Web Vitals',
        'type': 'kpi_grid',
        'section': '  Overview  ',
      });
      final blank = DashboardPanelDef.fromJson({
        'id': 'p2',
        'title': 'Legacy panel',
        'type': 'stat',
        'section': '   ',
      });
      final absent = DashboardPanelDef.fromJson({
        'id': 'p3',
        'title': 'Default panel',
        'type': 'stat',
      });
      expect(tagged.section, 'Overview');
      expect(blank.section, isNull);
      expect(absent.section, isNull);
    });

    test('parses kpi_grid, series thresholds, and table v1.1 fields', () {
      final kpi = PanelData.fromJson({
        'kind': 'kpi_grid',
        'items': [
          {
            'label': 'LCP p75',
            'value': 2180,
            'text': '2,180',
            'unit': 'ms',
            'severity': 'ok',
            'caption': 'Target <= 2.5s',
          },
          {'label': 'INP p75', 'value': null, 'unit': 'ms'},
        ],
      });
      expect(kpi, isA<KpiGridPanelData>());
      final kpiData = kpi as KpiGridPanelData;
      expect(kpiData.items.length, 2);
      expect(kpiData.items[0].label, 'LCP p75');
      expect(kpiData.items[0].value, 2180);
      expect(kpiData.items[0].text, '2,180');
      expect(kpiData.items[0].unit, 'ms');
      expect(kpiData.items[0].severity, 'ok');
      expect(kpiData.items[0].caption, 'Target <= 2.5s');
      expect(kpiData.items[1].value, isNull);
      expect(kpiData.items[1].severity, isNull);

      final series = PanelData.fromJson({
        'kind': 'series',
        'style': 'line',
        'unit': 'ms',
        'thresholds': [
          {'value': 2500, 'severity': 'warning', 'label': 'Needs work'},
          {'value': 4000, 'severity': 'critical', 'label': 'Poor'},
          {'value': 'not-a-number', 'severity': 'warning', 'label': 'Skip'},
        ],
        'series': [
          {
            'name': 'LCP p75',
            'points': [
              ['2026-06-12T10:00:00Z', 1900],
              ['2026-06-12T11:00:00Z', 2180],
            ],
          },
        ],
      });
      expect(series, isA<SeriesPanelData>());
      final seriesData = series as SeriesPanelData;
      expect(seriesData.thresholds.length, 2);
      expect(seriesData.thresholds[0].value, 2500);
      expect(seriesData.thresholds[0].severity, 'warning');
      expect(seriesData.thresholds[0].label, 'Needs work');
      expect(seriesData.thresholds[1].value, 4000);

      final table = PanelData.fromJson({
        'kind': 'table',
        'columns': [
          {'key': 'route', 'label': 'Route', 'type': 'string'},
          {'key': 'route', 'label': 'Dup Route', 'type': 'string'},
          {'key': 'lcp', 'label': 'LCP', 'type': 'number', 'unit': 'ms'},
        ],
        'rows': [
          ['/checkout', 'ignored', 2180],
        ],
        'row_severities': [
          [null, 'critical', 'warning'],
        ],
        'row_details': [
          {
            'title': 'Route /checkout',
            'fields': [
              {'label': 'Host', 'value': 'web01.example.com'},
              {'label': 'LCP p75', 'value': '2,180 ms'},
            ],
            'link': {'type': 'device', 'id': 'dev-001'},
          },
        ],
      });
      expect(table, isA<TablePanelData>());
      final tableData = table as TablePanelData;
      expect(tableData.columns.length, 2);
      expect(tableData.columns[1].unit, 'ms');
      // Deduplicated column stays aligned with rowSeverities.
      expect(tableData.rowSeverities, [
        [null, 'warning'],
      ]);
      expect(tableData.rowDetails.length, 1);
      expect(tableData.rowDetails[0].title, 'Route /checkout');
      expect(tableData.rowDetails[0].fields.length, 2);
      expect(tableData.rowDetails[0].link?.type, 'device');
      expect(tableData.rowDetails[0].link?.id, 'dev-001');
    });
  });
}
