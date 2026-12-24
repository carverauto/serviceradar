import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';
import 'package:serviceradar_mobile/widgets/shift_states.dart';

Widget _wrap(Widget child, {bool disableAnimations = false}) {
  return MaterialApp(
    theme: buildShiftTheme(Brightness.light, TargetPlatform.iOS),
    home: MediaQuery(
      data: MediaQueryData(disableAnimations: disableAnimations),
      child: Scaffold(body: child),
    ),
  );
}

void main() {
  testWidgets('ShiftAlert404Banner renders exact upgrade copy', (tester) async {
    await tester.pumpWidget(
      _wrap(const ShiftAlert404Banner(name: 'North Site')),
    );

    expect(
      find.text(
        'North Site runs an older version of ServiceRadar that cannot do this from the app. Ask an administrator to update it.',
      ),
      findsOneWidget,
    );
  });

  testWidgets(
    'ShiftNoStarRocksView shows exact copy and triggers guide share',
    (tester) async {
      var shared = false;
      await tester.pumpWidget(
        _wrap(ShiftNoStarRocksView(onShareGuide: () => shared = true)),
      );

      expect(
        find.text('Traffic between hosts is not recorded here'),
        findsOneWidget,
      );
      await tester.tap(find.text('Share setup guide'));
      expect(shared, isTrue);
    },
  );

  testWidgets('ShiftUndoBar commits after 5 seconds when not undone', (
    tester,
  ) async {
    var undone = false;
    var committed = false;

    await tester.pumpWidget(
      _wrap(
        ShiftUndoBar(
          message: 'Acknowledged 3 alerts',
          onUndo: () => undone = true,
          onCommit: () => committed = true,
        ),
      ),
    );

    await tester.pump(const Duration(seconds: 4));
    expect(committed, isFalse);
    expect(undone, isFalse);

    await tester.pump(const Duration(seconds: 1));
    expect(committed, isTrue);
    expect(undone, isFalse);
  });

  testWidgets('ShiftUndoBar cancels commit when Undo is tapped', (
    tester,
  ) async {
    var undone = false;
    var committed = false;

    await tester.pumpWidget(
      _wrap(
        ShiftUndoBar(
          message: 'Acknowledged 3 alerts',
          onUndo: () => undone = true,
          onCommit: () => committed = true,
        ),
      ),
    );

    await tester.pump(const Duration(seconds: 2));
    await tester.tap(find.text('Undo'));
    expect(undone, isTrue);

    await tester.pump(const Duration(seconds: 5));
    expect(committed, isFalse);
  });

  testWidgets('ShiftStaleBanner formats offline and cached states', (
    tester,
  ) async {
    await tester.pumpWidget(
      _wrap(
        Column(
          children: <Widget>[
            ShiftStaleBanner(
              offline: true,
              since: DateTime(2026, 12, 24, 9, 5),
            ),
            ShiftStaleBanner(
              offline: false,
              since: DateTime(2026, 12, 24, 14, 30),
            ),
          ],
        ),
      ),
    );

    expect(find.text('No connection since 09:05'), findsOneWidget);
    expect(find.text('as of 14:30'), findsOneWidget);
  });

  testWidgets('ShiftErrorView sanitizes SQL/DB internals and retries', (
    tester,
  ) async {
    var retried = false;
    await tester.pumpWidget(
      _wrap(
        ShiftErrorView(
          message:
              'Postgres error: syntax error at or near SELECT * FROM devices',
          onRetry: () => retried = true,
        ),
      ),
    );

    expect(find.textContaining('Postgres'), findsNothing);
    expect(find.textContaining('SELECT'), findsNothing);
    expect(
      find.text('Could not load this right now. Try again in a moment.'),
      findsOneWidget,
    );
    await tester.tap(find.text('Try again'));
    expect(retried, isTrue);
  });

  testWidgets(
    'ShiftSkeleton pulses normally and disables pulsing under reduced motion',
    (tester) async {
      final descendantPulse = find.descendant(
        of: find.byType(ShiftSkeleton),
        matching: find.byType(AnimatedBuilder),
      );

      await tester.pumpWidget(
        _wrap(
          ShiftSkeleton.block(width: 120, height: 20),
          disableAnimations: false,
        ),
      );
      expect(descendantPulse, findsOneWidget);

      await tester.pumpWidget(
        _wrap(
          ShiftSkeleton.block(width: 120, height: 20),
          disableAnimations: true,
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));
      expect(descendantPulse, findsNothing);
    },
  );
}
