import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/core/models/srql_result.dart';
import 'package:serviceradar_mobile/core/queries/question_model.dart';
import 'package:serviceradar_mobile/features/explore/explore.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';

final DateTime _fixedNow = DateTime.utc(2026, 6, 15, 14, 37, 42);

Widget _wrap(Widget child) {
  return MaterialApp(
    theme: buildShiftTheme(Brightness.light, TargetPlatform.iOS),
    home: child,
  );
}

void main() {
  group('SrqlCatalog.fromJson', () {
    test('decodes the structured catalog entities map', () {
      final catalog = SrqlCatalog.fromJson(<String, Object?>{
        'control_tokens': <Object?>[],
        'operators': <Object?>[],
        'version': 'v-test',
        'entities': <String, Object?>{
          'sample_logs': <String, Object?>{
            'default_filter_field': 'message',
            'default_sort': <String, Object?>{
              'field': 'timestamp',
              'direction': 'desc',
            },
            'default_time': 'last_24h',
            'enums': <String, Object?>{
              'severity_text': <String>['ERROR', 'WARN'],
            },
            'fields': <String, Object?>{
              'filter': <String>['message', 'severity_text'],
              'numeric': <String>['severity_number'],
            },
            'label': 'Sample logs',
          },
          'sample_inventory': <String, Object?>{
            'default_filter_field': '',
            'default_sort': <String, Object?>{'field': '', 'direction': 'desc'},
            'default_time': '',
            'enums': <String, Object?>{},
            'fields': <String, Object?>{
              'filter': <String>['hostname'],
            },
            'label': 'Sample inventory',
          },
        },
      });

      final byName = {for (final e in catalog.entities) e.name: e};
      final logs = byName['sample_logs']!;
      expect(logs.label, 'Sample logs');
      expect(logs.fields, <String>['message', 'severity_text']);
      expect(logs.knownValues['severity_text'], <String>['ERROR', 'WARN']);
      expect(logs.defaultTime, 'time:last_24h');
      expect(logs.defaultSortField, 'timestamp');
      expect(logs.defaultSortDir, 'desc');
      expect(logs.defaultFilterField, 'message');

      final inventory = byName['sample_inventory']!;
      expect(inventory.fields, <String>['hostname']);
      expect(inventory.defaultTime, isNull);
      expect(inventory.defaultSortField, isNull);
      expect(inventory.defaultSortDir, isNull);
      expect(inventory.defaultFilterField, isNull);
    });
  });

  group('SentenceQuestion.parseAny', () {
    test('keeps SentenceQuestion.parse strict while parseAny supports catalog entities', () {
      expect(SentenceQuestion.parse('in:flows'), isNull);
      expect(SentenceQuestion.parse('in:camera_sources'), isNull);

      final parsed = SentenceQuestion.parseAny(
        'in:flows protocol_name:TCP dst_endpoint_port:443 time:last_1h sort:time:desc limit:50',
      );
      expect(parsed, isNotNull);
      expect(parsed!.isCustomEntity, isTrue);
      expect(parsed.sourceEntity, 'flows');
      expect(parsed.time, 'time:last_1h');
      expect(parsed.sort, 'sort:time:desc');
      expect(parsed.extra, [
        'protocol_name:TCP',
        'dst_endpoint_port:443',
        'limit:50',
      ]);
      expect(
        parsed.toSrql(),
        'in:flows protocol_name:TCP dst_endpoint_port:443 time:last_1h sort:time:desc limit:50',
      );

      final ordered = SentenceQuestion.parseAny(
        'in:flows protocol_name:TCP limit:50 time:last_1h sort:time:desc',
      )!;
      expect(ordered.time, 'time:last_1h');
      expect(ordered.sort, 'sort:time:desc');
      expect(ordered.extra, ['protocol_name:TCP', 'limit:50']);
      expect(SentenceQuestion.parseAny('in:logs in:flows'), isNull);
      expect(SentenceQuestion.parseAny('no source here'), isNull);
    });

    test('preserves token order for trailing-limit queries while keeping time and sort editable', () {
      const query = 'in:logs time:last_24h sort:timestamp:desc limit:50';
      final parsed = SentenceQuestion.parseAny(query)!;

      expect(parsed.time, 'time:last_24h');
      expect(parsed.sort, 'sort:timestamp:desc');
      expect(parsed.extra, <String>['limit:50']);
      expect(parsed.toSrql(), query);

      expect(
        parsed.copyWith(clearTime: true).toSrql(),
        'in:logs sort:timestamp:desc limit:50',
      );
      expect(
        parsed.copyWith(clearSort: true).toSrql(),
        'in:logs time:last_24h limit:50',
      );
      expect(
        parsed.copyWith(clearTime: true, clearSort: true).toSrql(),
        'in:logs limit:50',
      );
      expect(
        parsed.copyWith(sort: 'sort:service_name:asc').toSrql(),
        'in:logs time:last_24h sort:service_name:asc limit:50',
      );
      expect(
        parsed.copyWith(time: 'time:last_1h').toSrql(),
        'in:logs time:last_1h sort:timestamp:desc limit:50',
      );
      expect(
        parsed.copyWith(extra: const <String>['limit:100']).toSrql(),
        'in:logs time:last_24h sort:timestamp:desc limit:100',
      );
      expect(
        parsed
            .copyWith(extra: const <String>['limit:50', 'severity_text:ERROR'])
            .toSrql(),
        'in:logs time:last_24h sort:timestamp:desc limit:50 severity_text:ERROR',
      );

      final statsQuery =
          'in:logs stats:"count() as hits by service_name" sort:hits:asc limit:5';
      final parsedStats = SentenceQuestion.parseAny(statsQuery)!;
      expect(parsedStats.sort, 'sort:hits:asc');
      expect(
        parsedStats.copyWith(sort: 'sort:service_name:asc').toSrql(),
        'in:logs stats:"count() as hits by service_name" sort:service_name:asc limit:5',
      );
      expect(
        parsedStats.copyWith(clearSort: true).toSrql(),
        'in:logs stats:"count() as hits by service_name" limit:5',
      );

      // Duplicate time/sort tokens remain verbatim in extra.
      const dupQuery = 'in:logs time:last_1h time:last_24h limit:50';
      final parsedDup = SentenceQuestion.parseAny(dupQuery)!;
      expect(parsedDup.time, isNull);
      expect(parsedDup.extra, <String>[
        'time:last_1h',
        'time:last_24h',
        'limit:50',
      ]);
      expect(parsedDup.toSrql(), dupQuery);
    });

    test(
      'reconciles single removal of extra tokens without shifting time or sort',
      () {
        const query =
            'in:logs time:last_24h body:timeout sort:timestamp:desc limit:50';
        final parsed = SentenceQuestion.parseAny(query)!;
        expect(
          parsed.copyWith(extra: const <String>['limit:50']).toSrql(),
          'in:logs time:last_24h sort:timestamp:desc limit:50',
        );
        expect(
          parsed.copyWith(extra: const <String>['body:timeout']).toSrql(),
          'in:logs time:last_24h body:timeout sort:timestamp:desc',
        );
        expect(
          parsed.copyWith(extra: const <String>[]).toSrql(),
          'in:logs time:last_24h sort:timestamp:desc',
        );
      },
    );
  });

  group('QuestionBuilderSheet trailing-limit queries', () {
    testWidgets(
      'displays time and sort, clears both cleanly, and changes sort without duplicating tokens',
      (tester) async {
        const initialQuery =
            'in:logs time:last_24h sort:timestamp:desc limit:50';
        SentenceQuestion? returned;

        await tester.pumpWidget(
          _wrap(
            Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () async {
                    returned = await QuestionBuilderSheet.show(
                      context,
                      initialQuestion: SentenceQuestion.parseAny(initialQuery)!,
                      now: _fixedNow,
                    );
                  },
                  child: const Text('Open builder'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open builder'));
        await tester.pumpAndSettle();

        final srqlField = tester.widget<TextField>(
          find.byKey(const ValueKey<String>('builder_srql_bar')),
        );
        expect(srqlField.controller?.text, initialQuery);
        expect(find.text('24h'), findsOneWidget);
        expect(find.text('Sort: timestamp desc'), findsOneWidget);
        expect(find.text('any time'), findsNothing);
        expect(find.text('Sort: Default'), findsNothing);

        // Change sort without duplicating sort: token.
        final sortPill = find.byKey(
          const ValueKey<String>('builder_sort_pill'),
        );
        await tester.ensureVisible(sortPill);
        await tester.tap(sortPill);
        await tester.pumpAndSettle();
        final serviceRow = find.byKey(
          const ValueKey<String>('builder_sort_field_service_name'),
        );
        await tester.scrollUntilVisible(
          serviceRow,
          120,
          scrollable: find.byType(Scrollable).last,
        );
        await tester.tap(serviceRow);
        await tester.pumpAndSettle();
        expect(
          srqlField.controller?.text,
          'in:logs time:last_24h sort:service_name:desc limit:50',
        );
        expect(
          RegExp(r'\bsort:').allMatches(srqlField.controller!.text).length,
          1,
        );

        // Clear sort.
        final defaultSortRow = find.byKey(
          const ValueKey<String>('builder_sort_default'),
        );
        await tester.scrollUntilVisible(
          defaultSortRow,
          -120,
          scrollable: find.byType(Scrollable).last,
        );
        await tester.tap(defaultSortRow);
        await tester.pumpAndSettle();
        expect(srqlField.controller?.text, 'in:logs time:last_24h limit:50');
        expect(find.text('Sort: Default'), findsOneWidget);

        // Clear time.
        final timePill = find.byKey(
          const ValueKey<String>('builder_time_pill'),
        );
        await tester.ensureVisible(timePill);
        await tester.tap(timePill);
        await tester.pumpAndSettle();
        final anyTimeRow = find.byKey(
          const ValueKey<String>('builder_time_any'),
        );
        await tester.scrollUntilVisible(
          anyTimeRow,
          120,
          scrollable: find.byType(Scrollable).last,
        );
        await tester.tap(anyTimeRow);
        await tester.pumpAndSettle();
        expect(srqlField.controller?.text, 'in:logs limit:50');
        expect(find.text('any time'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey<String>('builder_show_button')),
        );
        await tester.pumpAndSettle();
        expect(returned?.toSrql(), 'in:logs limit:50');
      },
    );
  });

  group('Rich Logs View & LogDetailScreen', () {
    testWidgets(
      'renders severity pill, service, host, body, chips, and timestamp',
      (tester) async {
        final rows = <Map<String, Object?>>[
          <String, Object?>{
            'severity_text': 'ERROR',
            'severity_number': 17,
            'service_name': 'checkout-api',
            'hostname': 'app-01.example.invalid',
            'scope_name': 'http.server',
            'timestamp': _fixedNow
                .subtract(const Duration(minutes: 2))
                .toIso8601String(),
            'body':
                'Upstream payment gateway returned HTTP 503 after 3 retries',
            'trace_id': '0123456789abcdef0123456789abcdef',
            'span_id': '0123456789abcdef',
            'attributes': <String, Object?>{
              'http.status': 503,
              'route': '/v1/charge',
            },
            'resource_attributes': <String, Object?>{
              'deployment.environment': 'synthetic',
            },
          },
          <String, Object?>{
            'severity_text': 'WARN',
            'service_name': 'worker-02',
            'observed_timestamp': _fixedNow
                .subtract(const Duration(minutes: 10))
                .toIso8601String(),
            'body': '',
            'attributes': <String, Object?>{'queue': 'email', 'depth': 412},
          },
        ];

        await tester.pumpWidget(
          _wrap(
            QuestionResultsScreen(
              initialQuestion: SentenceQuestion(
                kind: QuestionKind.logs,
                time: 'time:last_1h',
              ),
              initialResults: QuestionResultsData(
                totalCount: rows.length,
                rows: rows,
              ),
              now: _fixedNow,
            ),
          ),
        );

        expect(find.text('ERROR'), findsOneWidget);
        expect(find.text('WARN'), findsOneWidget);
        expect(
          find.text('checkout-api · app-01.example.invalid'),
          findsOneWidget,
        );
        expect(
          find.text(
            'Upstream payment gateway returned HTTP 503 after 3 retries',
          ),
          findsOneWidget,
        );
        expect(find.textContaining('2m ago'), findsOneWidget);
        expect(find.text('http.status=503'), findsOneWidget);
        expect(find.text('route=/v1/charge'), findsOneWidget);
        // Empty body falls back to synthesized attribute preview, never blank.
        expect(find.textContaining('queue=email depth=412'), findsOneWidget);

        // Tap first log row to push LogDetailScreen.
        await tester.tap(
          find.byKey(const ValueKey<String>('log_result_row_0')),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey<String>('log_detail_screen')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('log_detail_body')),
          findsOneWidget,
        );
        expect(find.text('checkout-api'), findsOneWidget);
        expect(find.text('http.server'), findsOneWidget);
        expect(find.text('0123456789abcdef0123456789abcdef'), findsOneWidget);

        // Attributes & resource ExpansionTile starts collapsed.
        expect(
          find.text('"deployment.environment": "synthetic"'),
          findsNothing,
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('log_detail_attributes_tile')),
        );
        await tester.pumpAndSettle();
        expect(
          find.textContaining('"deployment.environment": "synthetic"'),
          findsOneWidget,
        );
      },
    );

    testWidgets('generic non-log rows render metadata and open detail screen', (
      tester,
    ) async {
      final rows = <Map<String, Object?>>[
        <String, Object?>{
          'hostname': 'edge-rtr-01.example.invalid',
          'status': 'unavailable',
          'ip': '192.0.2.10',
          'last_seen': _fixedNow
              .subtract(const Duration(minutes: 5))
              .toIso8601String(),
        },
      ];

      await tester.pumpWidget(
        _wrap(
          QuestionResultsScreen(
            initialQuestion: SentenceQuestion(kind: QuestionKind.devices),
            initialResults: QuestionResultsData(totalCount: 1, rows: rows),
            now: _fixedNow,
          ),
        ),
      );

      expect(find.text('edge-rtr-01.example.invalid'), findsOneWidget);
      expect(find.textContaining('192.0.2.10'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('result_row_0')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('result_row_detail_screen')),
        findsOneWidget,
      );
      expect(find.text('192.0.2.10'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey<String>('result_detail_json_tile')),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('"ip": "192.0.2.10"'), findsOneWidget);
    });
  });

  group('Web-style QuestionBuilderSheet', () {
    testWidgets(
      '+ button adds, edits, and removes real SRQL filters and updates live bar',
      (tester) async {
        SentenceQuestion? returned;
        final initial = SentenceQuestion(
          kind: QuestionKind.logs,
          time: 'time:last_1h',
        );

        await tester.pumpWidget(
          _wrap(
            Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () async {
                    returned = await QuestionBuilderSheet.show(
                      context,
                      initialQuestion: initial,
                      now: _fixedNow,
                    );
                  },
                  child: const Text('Open builder'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open builder'));
        await tester.pumpAndSettle();

        // Tap + button to open the Add filter composer.
        await tester.tap(
          find.byKey(const ValueKey<String>('builder_add_token_button')),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey<String>('builder_filter_field_input')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('builder_filter_value_input')),
          findsOneWidget,
        );

        // Tap known value quick chip "ERROR" for default field severity_text.
        await tester.tap(
          find.byKey(const ValueKey<String>('builder_known_val_ERROR')),
        );
        await tester.pump();
        final addBtn = find.byKey(
          const ValueKey<String>('builder_add_filter_submit'),
        );
        await tester.ensureVisible(addBtn);
        await tester.pumpAndSettle();
        await tester.tap(addBtn);
        await tester.pumpAndSettle();

        // Verify live SRQL bar and pill updated.
        final srqlField = tester.widget<TextField>(
          find.byKey(const ValueKey<String>('builder_srql_bar')),
        );
        expect(srqlField.controller?.text, contains('severity_text:ERROR'));
        expect(
          find.byKey(const ValueKey<String>('builder_filter_pill_0')),
          findsOneWidget,
        );

        // Tap + again to add a second contains filter on service_name.
        final plusBtn = find.byKey(
          const ValueKey<String>('builder_add_token_button'),
        );
        await tester.ensureVisible(plusBtn);
        await tester.pumpAndSettle();
        await tester.tap(plusBtn);
        await tester.pumpAndSettle();
        final serviceChip = find.byKey(
          const ValueKey<String>('builder_field_chip_service_name'),
        );
        await tester.ensureVisible(serviceChip);
        await tester.pumpAndSettle();
        await tester.tap(serviceChip);
        await tester.pump();
        final containsChip = find.byKey(
          const ValueKey<String>('builder_op_contains'),
        );
        await tester.ensureVisible(containsChip);
        await tester.pumpAndSettle();
        await tester.tap(containsChip);
        await tester.pump();
        await tester.enterText(
          find.byKey(const ValueKey<String>('builder_filter_value_input')),
          'core',
        );
        await tester.pump();
        final addBtn2 = find.byKey(
          const ValueKey<String>('builder_add_filter_submit'),
        );
        await tester.ensureVisible(addBtn2);
        await tester.pumpAndSettle();
        await tester.tap(addBtn2);
        await tester.pumpAndSettle();

        expect(srqlField.controller?.text, contains('service_name:"%core%"'));

        // Tap the first filter pill to edit it.
        final firstPill = find.byKey(
          const ValueKey<String>('builder_filter_pill_0'),
        );
        await tester.ensureVisible(firstPill);
        await tester.pumpAndSettle();
        await tester.tap(firstPill);
        await tester.pumpAndSettle();
        expect(find.text('Update filter'), findsOneWidget);
        await tester.tap(
          find.byKey(const ValueKey<String>('builder_known_val_WARN')),
        );
        await tester.pump();
        final updateBtn = find.byKey(
          const ValueKey<String>('builder_add_filter_submit'),
        );
        await tester.ensureVisible(updateBtn);
        await tester.pumpAndSettle();
        await tester.tap(updateBtn);
        await tester.pumpAndSettle();

        expect(srqlField.controller?.text, contains('severity_text:WARN'));

        // Apply via Show button.
        await tester.tap(
          find.byKey(const ValueKey<String>('builder_show_button')),
        );
        await tester.pumpAndSettle();

        expect(returned, isNotNull);
        expect(returned!.toSrql(), contains('severity_text:WARN'));
        expect(returned!.toSrql(), contains('service_name:"%core%"'));
      },
    );

    testWidgets(
      'merges remote catalog, supports custom entities, sort, and limit',
      (tester) async {
        SentenceQuestion? returned;
        final remoteCatalog = SrqlCatalog.fromJson(<String, Object?>{
          'control_tokens': <Object?>[],
          'operators': <Object?>[],
          'version': 'v-test',
          'entities': <String, Object?>{
            'custom_events': <String, Object?>{
              'default_filter_field': 'tenant',
              'default_sort': <String, Object?>{
                'field': 'event_ts',
                'direction': 'desc',
              },
              'default_time': 'last_6h',
              'downsample': false,
              'enums': <String, Object?>{
                'code': <String>['E_TIMEOUT', 'E_AUTH'],
              },
              'fields': <String, Object?>{
                'address': <String>[],
                'array': <String>[],
                'boolean': <String>[],
                'filter': <String>['code', 'tenant'],
                'filter_downsample': <String>[],
                'numeric': <String>[],
                'series': <String>[],
                'stats': <String>[],
                'timestamp': <String>['event_ts'],
                'value': <String>[],
              },
              'label': 'Custom events',
              'route': null,
              'route_params': <String, Object?>{},
            },
          },
        });

        await tester.pumpWidget(
          _wrap(
            Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () async {
                    returned = await QuestionBuilderSheet.show(
                      context,
                      initialQuestion: SentenceQuestion(
                        kind: QuestionKind.logs,
                        time: 'time:last_1h',
                      ),
                      loadCatalog: () async => remoteCatalog,
                      now: _fixedNow,
                    );
                  },
                  child: const Text('Open builder'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open builder'));
        await tester.pumpAndSettle();

        // Switch entity to Flows (built-in catalog entry outside QuestionKind).
        await tester.tap(
          find.byKey(const ValueKey<String>('builder_entity_pill')),
        );
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.byKey(const ValueKey<String>('builder_kind_flows')),
          120,
          scrollable: find.byType(Scrollable).last,
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('builder_kind_flows')),
        );
        await tester.pumpAndSettle();

        // Set Limit to 50.
        await tester.tap(
          find.byKey(const ValueKey<String>('builder_limit_pill')),
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey<String>('builder_limit_50')),
        );
        await tester.pumpAndSettle();

        // Set Sort to bytes_total desc.
        await tester.tap(
          find.byKey(const ValueKey<String>('builder_sort_pill')),
        );
        await tester.pumpAndSettle();
        final sortBytesRow = find.byKey(
          const ValueKey<String>('builder_sort_field_bytes_total'),
        );
        await tester.scrollUntilVisible(
          sortBytesRow,
          120,
          scrollable: find.byType(Scrollable).last,
        );
        await tester.ensureVisible(sortBytesRow);
        await tester.pumpAndSettle();
        await tester.tap(sortBytesRow);
        await tester.pumpAndSettle();

        await tester.tap(
          find.byKey(const ValueKey<String>('builder_show_button')),
        );
        await tester.pumpAndSettle();

        expect(returned, isNotNull);
        expect(returned!.isCustomEntity, isTrue);
        expect(returned!.sourceEntity, 'flows');
        expect(
          returned!.toSrql(),
          'in:flows limit:50 time:last_1h sort:bytes_total:desc',
        );
      },
    );

    testWidgets('live SRQL bar validates input and syncs back to draft', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(
          QuestionBuilderSheet(
            initialQuestion: SentenceQuestion(
              kind: QuestionKind.logs,
              time: 'time:last_1h',
            ),
            now: _fixedNow,
          ),
        ),
      );

      final bar = find.byKey(const ValueKey<String>('builder_srql_bar'));
      await tester.enterText(bar, 'bad query without source');
      await tester.pump();
      expect(find.text('Enter a single in:<entity> query'), findsOneWidget);

      await tester.enterText(
        bar,
        'in:otel_traces status_code:ERROR time:last_30m',
      );
      await tester.pump();
      expect(find.text('Enter a single in:<entity> query'), findsNothing);
      expect(find.text('In: OTel traces'), findsOneWidget);
      expect(find.text('status_code:ERROR'), findsOneWidget);
    });
  });

  group('Editable SRQL runs the displayed query', () {
    test('a stats query with its own alias, sort and limit runs unchanged', () {
      const typed =
          'in:logs stats:"count() as hits by service_name" sort:hits:asc limit:5';
      final parsed = SentenceQuestion.parseAny(typed)!;
      expect(parsed.toSrql(), typed);
    });

    test('a literal body equality is not rewritten to a substring match', () {
      const typed = 'in:logs body:timeout time:last_1h sort:timestamp:desc';
      final parsed = SentenceQuestion.parseAny(typed)!;
      expect(parsed.toSrql(), typed);
      expect(parsed.toSrql(), isNot(contains('%timeout%')));
    });

    test('a query the builder renders itself keeps its structured form', () {
      final built = SentenceQuestion(
        kind: QuestionKind.logs,
        conditions: const <String, QuestionCondition>{
          'level': QuestionCondition(values: <String>['error']),
        },
        time: 'time:last_1h',
      );
      final parsed = SentenceQuestion.parseAny(built.toSrql())!;
      expect(parsed.isCustomEntity, isFalse);
      expect(parsed.conditions['level']!.values, <String>['error']);
      expect(parsed.toSrql(), built.toSrql());
    });

    testWidgets('Show is disabled while the SRQL bar holds an invalid query', (
      tester,
    ) async {
      SentenceQuestion? returned;
      await tester.pumpWidget(
        _wrap(
          Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async {
                  returned = await QuestionBuilderSheet.show(
                    context,
                    initialQuestion: SentenceQuestion(
                      kind: QuestionKind.logs,
                      time: 'time:last_1h',
                    ),
                    now: _fixedNow,
                  );
                },
                child: const Text('Open builder'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open builder'));
      await tester.pumpAndSettle();

      final bar = find.byKey(const ValueKey<String>('builder_srql_bar'));
      final show = find.byKey(const ValueKey<String>('builder_show_button'));

      await tester.enterText(bar, 'in:logs in:flows');
      await tester.pump();
      expect(tester.widget<FilledButton>(show).onPressed, isNull);

      const typed =
          'in:logs stats:"count() as hits by service_name" sort:hits:asc limit:5';
      await tester.enterText(bar, typed);
      await tester.pump();
      expect(tester.widget<FilledButton>(show).onPressed, isNotNull);
      await tester.ensureVisible(show);
      await tester.tap(show);
      await tester.pumpAndSettle();
      expect(returned?.toSrql(), typed);
    });

    testWidgets(
      'a malformed in: search shows an error instead of a log search',
      (tester) async {
        final opened = <SentenceQuestion>[];
        await tester.pumpWidget(
          _wrap(
            ExploreScreen(clock: () => _fixedNow, onOpenQuestion: opened.add),
          ),
        );
        await tester.pump();

        await tester.enterText(
          find.byType(TextField).first,
          'in:logs in:flows',
        );
        await tester.testTextInput.receiveAction(TextInputAction.search);
        await tester.pump();

        expect(opened, isEmpty);
        expect(
          find.byKey(const ValueKey<String>('explore_search_error')),
          findsOneWidget,
        );
      },
    );
  });
}
