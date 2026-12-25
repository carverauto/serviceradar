import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';
import 'package:serviceradar_mobile/widgets/shift_state_field.dart';

Widget _wrap(Widget child, {bool disableAnimations = false}) {
  return MaterialApp(
    theme: buildShiftTheme(Brightness.light, TargetPlatform.iOS),
    home: MediaQuery(
      data: MediaQueryData(disableAnimations: disableAnimations),
      child: Scaffold(
        body: Padding(padding: const EdgeInsets.all(16), child: child),
      ),
    ),
  );
}

void main() {
  testWidgets('renders all 5 ShiftFieldState variants correctly', (
    tester,
  ) async {
    await tester.pumpWidget(
      _wrap(
        const SingleChildScrollView(
          child: Column(
            children: <Widget>[
              ShiftStateField(
                state: ShiftFieldState.critical,
                verdict: 'Two devices offline',
                subtitle: 'Site North',
              ),
              ShiftStateField(
                state: ShiftFieldState.criticalAck,
                verdict: 'Acknowledged outage',
              ),
              ShiftStateField(
                state: ShiftFieldState.warning,
                verdict: 'High packet loss',
              ),
              ShiftStateField(
                state: ShiftFieldState.calm,
                verdict: 'All reachable',
              ),
              ShiftStateField(
                state: ShiftFieldState.stale,
                verdict: 'Saved view',
                meta: 'as of 14:20',
              ),
            ],
          ),
        ),
      ),
    );

    expect(find.text('Two devices offline'), findsOneWidget);
    expect(find.text('Acknowledged outage'), findsOneWidget);
    expect(find.text('High packet loss'), findsOneWidget);
    expect(find.text('All reachable'), findsOneWidget);
    expect(find.text('Saved view'), findsOneWidget);

    // Check colors and edges.
    Color? boxColor(ShiftFieldState state) {
      final container = tester.widget<Container>(
        find.byKey(ValueKey<String>('shift_state_field_${state.name}')),
      );
      return (container.decoration as BoxDecoration).color;
    }

    expect(boxColor(ShiftFieldState.critical), ShiftFieldColors.light.critical);
    expect(boxColor(ShiftFieldState.calm), ShiftFieldColors.light.calm);
    expect(boxColor(ShiftFieldState.stale), ShiftColors.light.surface);
    expect(boxColor(ShiftFieldState.stale), isNot(ShiftFieldColors.light.calm));
    expect(
      find.byKey(const ValueKey<String>('shift_stale_hatch_edge')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('shift_accent_edge_criticalAck')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('shift_accent_edge_warning')),
      findsOneWidget,
    );
  });

  testWidgets(
    'critical drain animates normally and halts under reduced motion',
    (tester) async {
      await tester.pumpWidget(
        _wrap(
          const ShiftStateField(
            state: ShiftFieldState.critical,
            verdict: 'Alert',
            animateDrain: true,
            drainDuration: Duration(seconds: 1),
          ),
          disableAnimations: false,
        ),
      );

      double widthFactor() {
        final box = tester.widget<FractionallySizedBox>(
          find.ancestor(
            of: find.byKey(const ValueKey<String>('shift_drain_bar')),
            matching: find.byType(FractionallySizedBox),
          ),
        );
        return box.widthFactor!;
      }

      expect(widthFactor(), closeTo(1.0, 0.01));
      await tester.pump(const Duration(milliseconds: 500));
      expect(widthFactor(), lessThan(0.9));

      // Reduced motion keeps the drain bar static at full fraction.
      await tester.pumpWidget(
        _wrap(
          const ShiftStateField(
            state: ShiftFieldState.critical,
            verdict: 'Alert',
            animateDrain: true,
            drainDuration: Duration(seconds: 1),
          ),
          disableAnimations: true,
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));
      expect(widthFactor(), closeTo(1.0, 0.01));
    },
  );
}
