import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';
import 'package:serviceradar_mobile/widgets/shift_rows.dart';

Widget _wrap(Widget child) {
  return MaterialApp(
    theme: buildShiftTheme(Brightness.light, TargetPlatform.iOS),
    home: Scaffold(body: child),
  );
}

void main() {
  testWidgets('MiddleEllipsisText truncates long hostnames in the middle', (
    tester,
  ) async {
    const hostname = 'core-switch-building-a-floor-04.example.internal';
    await tester.pumpWidget(
      _wrap(
        const SizedBox(
          width: 180,
          child: MiddleEllipsisText(hostname, style: TextStyle(fontSize: 15)),
        ),
      ),
    );

    final rendered = tester.widget<Text>(find.byType(Text));
    expect(rendered.data, isNot(equals(hostname)));
    expect(rendered.data, contains(MiddleEllipsisText.ellipsis));
    expect(rendered.data!.startsWith('core'), isTrue);
    expect(rendered.data!.endsWith('nal'), isTrue);
  });

  testWidgets('MiddleEllipsisText keeps short text unchanged', (tester) async {
    const shortName = 'gw-01.local';
    await tester.pumpWidget(
      _wrap(
        const SizedBox(
          width: 240,
          child: MiddleEllipsisText(shortName, style: TextStyle(fontSize: 15)),
        ),
      ),
    );

    final rendered = tester.widget<Text>(find.byType(Text));
    expect(rendered.data, shortName);
  });

  testWidgets('ShiftGroupRow renders label, count, and clamped bar fill', (
    tester,
  ) async {
    var tapped = false;
    await tester.pumpWidget(
      _wrap(
        ShiftGroupRow(
          label: 'Switches',
          count: 14,
          fraction: 0.7,
          trailing: ShiftTrailing.chevron,
          onTap: () => tapped = true,
        ),
      ),
    );

    expect(find.text('Switches'), findsOneWidget);
    expect(find.text('14'), findsOneWidget);
    final fill = tester.widget<FractionallySizedBox>(
      find.ancestor(
        of: find.byKey(const ValueKey<String>('shift_group_bar_fill')),
        matching: find.byType(FractionallySizedBox),
      ),
    );
    expect(fill.widthFactor, closeTo(0.7, 0.001));

    await tester.tap(find.text('Switches'));
    expect(tapped, isTrue);
  });

  testWidgets('ShiftRow omits placeholder dashes and shows trailing icon', (
    tester,
  ) async {
    await tester.pumpWidget(
      _wrap(
        const Column(
          children: <Widget>[
            ShiftRow(
              title: 'Edge router',
              subtitle: '—',
              value: '-',
              trailing: ShiftTrailing.chevron,
            ),
            ShiftRow(
              title: 'Core switch',
              value: '12 ms',
              trailing: ShiftTrailing.caret,
            ),
          ],
        ),
      ),
    );

    expect(find.text('—'), findsNothing);
    expect(find.text('-'), findsNothing);
    expect(find.text('12 ms'), findsOneWidget);
    expect(find.byIcon(Icons.chevron_right_rounded), findsOneWidget);
    expect(find.byIcon(Icons.expand_more_rounded), findsOneWidget);
  });
}
