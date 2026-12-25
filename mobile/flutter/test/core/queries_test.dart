import 'package:flutter_test/flutter_test.dart';
import 'package:serviceradar_mobile/core/models/device.dart';
import 'package:serviceradar_mobile/core/queries/query_builder.dart';
import 'package:serviceradar_mobile/core/queries/question_model.dart';

void main() {
  final now = DateTime.utc(2026, 6, 12, 12);
  final oneHourAgo = now.subtract(const Duration(hours: 1));

  group('SrqlQueryBuilder invariants', () {
    final allQueries = <String, String>{
      'openAlerts': SrqlQueryBuilder.openAlerts(),
      'openAlertsOfDevice': SrqlQueryBuilder.openAlertsOfDevice(
        'sr:00000000-0000-4000-8000-0000000000d1',
      ),
      'openAlertsWithoutDevice': SrqlQueryBuilder.openAlertsWithoutDevice(),
      'criticalOpenAlerts': SrqlQueryBuilder.criticalOpenAlerts(),
      'alertsBySeverity': SrqlQueryBuilder.alertsBySeverity(),
      'alertsByDevice': SrqlQueryBuilder.alertsByDevice(),
      'alertById': SrqlQueryBuilder.alertById('a1'),
      'alertsResolvedCount': SrqlQueryBuilder.alertsResolvedCount(),
      'newOpenAlerts': SrqlQueryBuilder.newOpenAlerts(),
      'raisedAlerts': SrqlQueryBuilder.raisedAlerts(),
      'deviceOpenAlertsCount': SrqlQueryBuilder.deviceOpenAlertsCount('d1'),
      'devicesByAvailability': SrqlQueryBuilder.devicesByAvailability(),
      'devicesBySite': SrqlQueryBuilder.devicesBySite(),
      'devicesByType': SrqlQueryBuilder.devicesByType(),
      'devicesByKind': SrqlQueryBuilder.devicesByKind(),
      'devicesOfflineBySite': SrqlQueryBuilder.devicesOfflineBySite(),
      'devicesByRisk': SrqlQueryBuilder.devicesByRisk(),
      'devicesAtRisk': SrqlQueryBuilder.devicesAtRisk(),
      'devicesOfflineScale': SrqlQueryBuilder.devicesOfflineScale(
        now: now,
        site: 'SITE01',
        network: '192.0.2.0/24',
        limit: 500,
      ),
      'devicesNotSeenOver30Days': SrqlQueryBuilder.devicesNotSeenOver30Days(
        now: now,
        network: '198.51.100.0/24',
      ),
      'devicesOnlineScale': SrqlQueryBuilder.devicesOnlineScale(
        site: 'SITE01',
        network: '203.0.113.0/24',
      ),
      'devicesSearchIp': SrqlQueryBuilder.devicesSearch('192.0.2.10'),
      'devicesSearchMac': SrqlQueryBuilder.devicesSearch('00-00-5E-00-53-01'),
      'devicesSearchHost': SrqlQueryBuilder.devicesSearch('host01'),
      'trafficTotal': SrqlQueryBuilder.trafficTotal(
        start: oneHourAgo,
        end: now,
      ),
      'trafficByReceiver': SrqlQueryBuilder.trafficByReceiver(
        start: oneHourAgo,
        end: now,
      ),
      'trafficBySender': SrqlQueryBuilder.trafficBySender(
        start: oneHourAgo,
        end: now,
      ),
      'trafficByConversation': SrqlQueryBuilder.trafficByConversation(
        start: oneHourAgo,
        end: now,
      ),
      'trafficByApplication': SrqlQueryBuilder.trafficByApplication(
        start: oneHourAgo,
        end: now,
      ),
      'trafficByPort': SrqlQueryBuilder.trafficByPort(
        start: oneHourAgo,
        end: now,
      ),
      'trafficByCountry': SrqlQueryBuilder.trafficByCountry(
        start: oneHourAgo,
        end: now,
      ),
      'trafficByExporter': SrqlQueryBuilder.trafficByExporter(
        start: oneHourAgo,
        end: now,
      ),
      'trafficByTransport': SrqlQueryBuilder.trafficByTransport(
        start: oneHourAgo,
        end: now,
      ),
      'trafficByDirection': SrqlQueryBuilder.trafficByDirection(
        start: oneHourAgo,
        end: now,
      ),
      'trafficOverTime': SrqlQueryBuilder.trafficOverTime(
        start: oneHourAgo,
        end: now,
      ),
      'largeInstallDevicesSummary':
          SrqlQueryBuilder.largeInstallDevicesSummary(),
      'largeInstallAlertsSummary': SrqlQueryBuilder.largeInstallAlertsSummary(),
      'largeInstallAnomaliesOpen': SrqlQueryBuilder.largeInstallAnomaliesOpen(),
      'largeInstallBgpPeers': SrqlQueryBuilder.largeInstallBgpPeers(),
      'largeInstallEvents': SrqlQueryBuilder.largeInstallEvents(),
      'largeInstallPortsDown': SrqlQueryBuilder.largeInstallPortsDown(),
      'largeInstallWeaknesses': SrqlQueryBuilder.largeInstallWeaknesses(),
      'camerasByState': SrqlQueryBuilder.camerasByState(),
      'camerasByVendor': SrqlQueryBuilder.camerasByVendor(),
      'logsByLevel': SrqlQueryBuilder.logsByLevel(),
    };

    test('never emits sort:severity:asc', () {
      for (final entry in allQueries.entries) {
        expect(
          entry.value,
          isNot(contains('sort:severity:asc')),
          reason: '${entry.key} must sort severity descending',
        );
      }
    });

    test('open alert queries always include acknowledged', () {
      expect(
        SrqlQueryBuilder.openAlerts(),
        contains('status:(pending,acknowledged,escalated)'),
      );
      expect(
        SrqlQueryBuilder.openAlertsOfDevice('d1'),
        contains('status:(pending,acknowledged,escalated)'),
      );
      expect(
        SrqlQueryBuilder.openAlertsWithoutDevice(),
        contains('status:(pending,acknowledged,escalated)'),
      );
      expect(
        SrqlQueryBuilder.criticalOpenAlerts(),
        contains('status:(pending,acknowledged,escalated)'),
      );
      expect(
        SrqlQueryBuilder.alertsBySeverity(),
        contains('status:(pending,acknowledged,escalated)'),
      );
    });

    test('every grouped count query specifies an explicit limit:', () {
      for (final entry in allQueries.entries) {
        if (entry.value.contains('stats:') && entry.value.contains(' by ')) {
          expect(
            entry.value,
            contains('limit:'),
            reason: '${entry.key} grouped count missing limit:',
          );
        }
      }
    });

    test('devices scale queries enforce 30d cutoff and <=100 row cap', () {
      final q = SrqlQueryBuilder.devicesOfflineScale(
        now: now,
        network: '192.0.2.0/24',
        limit: 999,
      );
      expect(q, contains('availability_changed_at:>=2026-05-13T12:00:00Z'));
      expect(q, contains('ip:"192.0.2.0/24"'));
      expect(q, endsWith('limit:100'));

      final stale = SrqlQueryBuilder.devicesNotSeenOver30Days(
        now: now,
        network: '198.51.100.0/24',
      );
      expect(stale, contains('availability_changed_at:<2026-05-13T12:00:00Z'));
      expect(stale, contains('limit:100'));
    });

    test('escapes quotes and backslashes cleanly', () {
      expect(srqlQuote(r'a "b" \ c'), r'"a \"b\" \\ c"');
    });
  });

  group('SentenceQuestion engine', () {
    const names = {
      'sr:00000000-0000-4000-8000-0000000000d1': 'sw-01',
      'sr:00000000-0000-4000-8000-0000000000d2': 'sw-02',
    };

    test('parses canonical SRQL into the expected sentence and back', () {
      final cases = <String, String>{
        'in:logs time:last_24h sort:timestamp:desc': 'Log lines, last 24 hours',
        'in:alerts severity:(critical,emergency) status:(pending,acknowledged,escalated) time:last_7d sort:severity:desc,triggered_at:desc,id:desc':
            'Critical alerts open, last 7 days',
        'in:interfaces latest:true if_admin_status:1 if_oper_status:2 sort:if_name:asc':
            'Ports down that should be up',
        'in:devices availability:unavailable tags.site:"SITE01" sort:last_seen:desc':
            'Devices offline at SITE01',
        'in:events severity:(High,Critical,Fatal) device_uid:("sr:00000000-0000-4000-8000-0000000000d1","sw-01","192.0.2.21") time:last_24h sort:time:desc':
            'Events rated high and above from sw-01, last 24 hours',
        'in:agents status:(connecting,disconnected,unavailable) sort:last_seen:desc':
            'Agents not connected',
      };
      for (final entry in cases.entries) {
        final parsed = SentenceQuestion.parse(entry.key);
        expect(parsed, isNotNull, reason: 'failed to parse: ${entry.key}');
        expect(parsed!.describe(names: names, now: now), entry.value);
        expect(parsed.toSrql(), entry.key);
      }
    });

    test(
      'open alerts include acknowledged, matching the web open-alert contract',
      () {
        final q = SentenceQuestion(
          kind: QuestionKind.alerts,
          conditions: const {
            'state': QuestionCondition(values: ['open']),
          },
        );
        expect(
          q.toSrql(),
          'in:alerts status:(pending,acknowledged,escalated) '
          'sort:severity:desc,triggered_at:desc,id:desc',
        );
        expect(q.toSrql(), contains(openAlertStatuses));

        final acknowledgedOnly = SentenceQuestion.parse(
          'in:alerts status:acknowledged',
        )!;
        expect(acknowledgedOnly.conditions['state']!.values, ['acknowledged']);
      },
    );

    test('quotes non-identifier severity and status values', () {
      final q = SentenceQuestion(
        kind: QuestionKind.alerts,
        conditions: const {
          'severity': QuestionCondition(values: ['high) OR (x']),
          'state': QuestionCondition(values: ['re opened']),
        },
      );
      expect(
        q.toSrql(),
        'in:alerts severity:"high) OR (x" status:"re opened" '
        'sort:severity:desc,triggered_at:desc,id:desc',
      );
    });

    test('skips conditions that carry no values instead of throwing', () {
      final q = SentenceQuestion(
        kind: QuestionKind.logs,
        conditions: const {
          'text': QuestionCondition(values: []),
          'trace': QuestionCondition(values: []),
          'device': QuestionCondition(values: []),
        },
      );
      expect(q.toSrql(), 'in:logs sort:timestamp:desc');
    });

    test('grouped questions use group fields Rust SRQL accepts', () {
      SentenceQuestion grouped(QuestionKind kind, String by) =>
          SentenceQuestion(kind: kind, view: QuestionView.group(by));
      expect(
        grouped(QuestionKind.logs, 'level').toSrql(),
        'in:logs stats:"count() as lines by severity" sort:lines:desc limit:100',
      );
      expect(
        grouped(QuestionKind.ports, 'device').toSrql(),
        'in:interfaces latest:true stats:"count() as ports by device_id" sort:ports:desc limit:100',
      );
      expect(
        grouped(QuestionKind.events, 'severity').toSrql(),
        'in:events stats:"count() as events by severity_id" sort:events:desc limit:100',
      );
      expect(
        grouped(QuestionKind.agents, 'status').toSrql(),
        'in:agents stats:"count() as total by status" sort:total:desc limit:100',
      );
    });

    test('grouped questions survive a parse of their own SRQL', () {
      const srql =
          'in:events stats:"count() as events by severity_id" sort:events:desc limit:100';
      final parsed = SentenceQuestion.parse(srql);
      expect(parsed, isNotNull);
      expect(parsed!.kind, QuestionKind.events);
      expect(parsed.view, const QuestionView.group('severity'));
      expect(parsed.extra, isEmpty);
      expect(parsed.toSrql(), srql);
    });

    test('preserves unknown clauses as "N more condition(s)"', () {
      final one = SentenceQuestion.parse(
        'in:logs !source_ip:192.0.2.5 time:last_1h sort:timestamp:desc',
      )!;
      expect(one.extra, ['!source_ip:192.0.2.5']);
      expect(one.describe(now: now), endsWith('1 more condition'));
      expect(one.toSrql(), contains('!source_ip:192.0.2.5'));

      final two = SentenceQuestion.parse(
        'in:logs service_name:"checkout-api" source:otel time:last_1h sort:timestamp:desc',
      )!;
      expect(two.extra.length, 2);
      expect(two.describe(now: now), endsWith('2 more conditions'));
    });

    test('renders group view mode and device names', () {
      final grouped = SentenceQuestion.parse(
        'in:alerts time:last_7d stats:"count() as alerts by device_uid" sort:alerts:desc',
      )!;
      expect(grouped.view, const QuestionView.group('device'));
      expect(grouped.describe(names: names, now: now), contains('by device'));
    });

    test('provides one-tap relaxation options', () {
      final q = SentenceQuestion.parse(
        'in:logs body:"%timeout%" device_id:"sr:00000000-0000-4000-8000-0000000000d1" custom:flag time:last_1h sort:timestamp:desc',
      )!;
      final options = q.relax();
      expect(options.map((o) => o.label), [
        'Remove text filter',
        'Expand time range',
        'Remove device filter',
        'Remove extra condition',
      ]);
      expect(options[1].question.time, 'time:last_6h');
    });

    test('a partial open-status list keeps its literal statuses', () {
      final pending = SentenceQuestion.parse('in:alerts status:pending')!;
      expect(pending.conditions['state']!.values, ['pending']);
      expect(pending.toSrql(), startsWith('in:alerts status:pending '));

      final twoOfThree = SentenceQuestion.parse(
        'in:alerts status:(pending,escalated)',
      )!;
      expect(twoOfThree.conditions['state']!.values, ['pending', 'escalated']);
      expect(twoOfThree.toSrql(), isNot(contains('acknowledged')));

      final allOpen = SentenceQuestion.parse(
        'in:alerts status:(pending,acknowledged,escalated)',
      )!;
      expect(allOpen.conditions['state']!.values, ['open']);
    });

    test('a negated device address survives a round trip', () {
      final q = SentenceQuestion(
        kind: QuestionKind.devices,
        conditions: const {
          'text': QuestionCondition(values: ['192.0.2.7'], negated: true),
        },
      );
      final srql = q.toSrql();
      expect(srql, startsWith('in:devices !ip:'));

      final reparsed = SentenceQuestion.parse(srql)!;
      expect(reparsed.conditions['text']!.negated, isTrue);
      expect(reparsed.conditions['text']!.values, ['192.0.2.7']);
      expect(reparsed.toSrql(), srql);
    });

    test('negated clauses without a sentence form stay verbatim', () {
      const cases = <String, String>{
        'in:events !severity:(High,Critical,Fatal) sort:time:desc':
            '!severity:(High,Critical,Fatal)',
        'in:agents !status:(connecting,disconnected,unavailable) sort:last_seen:desc':
            '!status:(connecting,disconnected,unavailable)',
        'in:devices !first_seen:last_7d sort:is_available:asc,availability:asc,hostname:asc':
            '!first_seen:last_7d',
        'in:interfaces latest:true !if_oper_status:1 sort:if_name:asc':
            '!if_oper_status:1',
      };
      for (final entry in cases.entries) {
        final parsed = SentenceQuestion.parse(entry.key);
        expect(parsed, isNotNull, reason: entry.key);
        expect(parsed!.extra, contains(entry.value), reason: entry.key);
        expect(parsed.toSrql(), contains(entry.value), reason: entry.key);
      }
    });

    test('rejects unsupported queries', () {
      expect(SentenceQuestion.parse('in:gateways'), isNull);
      expect(SentenceQuestion.parse('in:logs in:events'), isNull);
      expect(
        SentenceQuestion.parse(
          'in:logs time:last_24h stats:"count() as lines by time:1h"',
        ),
        isNull,
      );
      expect(SentenceQuestion.parse('in:camera_sources'), isNull);
      expect(SentenceQuestion.parse(''), isNull);
    });
  });

  group('SentenceQuestion negation and unmapped clauses', () {
    test('negated clauses read as their opposite meaning', () {
      expect(
        SentenceQuestion.parse('in:alerts !status:resolved')!.describe(),
        'Alerts not resolved',
      );
      expect(
        SentenceQuestion.parse(
          'in:devices !availability:unavailable',
        )!.describe(),
        'Devices not offline',
      );
      expect(
        SentenceQuestion.parse('in:devices !tags.site:lab-1')!.describe(),
        'Devices not at lab-1',
      );
      expect(
        SentenceQuestion.parse('in:events !device_uid:dev-1')!.describe(),
        'Events not from one device',
      );
    });

    test('severity_number survives on logs without a level clause', () {
      final parsed = SentenceQuestion.parse(
        'in:logs severity_number:>=13 time:last_1h',
      )!;
      expect(parsed.extra, contains('severity_number:>=13'));
      expect(parsed.toSrql(), contains('severity_number:>=13'));
    });

    test('availability values other than available/unavailable stay raw', () {
      final unknown = SentenceQuestion.parse(
        'in:devices availability:unknown',
      )!;
      expect(unknown.conditions.containsKey('state'), isFalse);
      expect(unknown.toSrql(), contains('availability:unknown'));
      expect(unknown.toSrql(), isNot(contains('availability:available')));

      final online = SentenceQuestion.parse(
        'in:devices availability:available',
      )!;
      expect(online.describe(), 'Devices online');
    });
  });

  group('classifyDeviceKind', () {
    test('normalizes known types and preserves compound non-network ones', () {
      expect(classifyDeviceKind('Access Point').name, 'Access points');
      expect(classifyDeviceKind('Outdoor WAP').name, 'Access points');
      expect(classifyDeviceKind('Core  switch').name, 'Switches');
      expect(classifyDeviceKind('Light Switch').name, 'Light Switch');
      expect(classifyDeviceKind('USB Hub').name, 'USB Hub');
      expect(classifyDeviceKind('Voice Gateway').name, 'Voice Gateway');
      expect(classifyDeviceKind('gateway').name, 'Routers');
      expect(classifyDeviceKind('Unknown').name, 'Other devices');
      expect(classifyDeviceKind('-').name, 'Other devices');
    });
  });
}
