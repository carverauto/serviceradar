import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';
import 'package:serviceradar_mobile/widgets/device_icon_widget.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'all 29 SVG device icons exist, match allKinds, and load via rootBundle',
    () async {
      final dir = Directory('assets/icons/devices');
      final diskKinds =
          dir
              .listSync()
              .whereType<File>()
              .where((f) => f.path.endsWith('.svg'))
              .map((f) => f.uri.pathSegments.last.replaceFirst('.svg', ''))
              .toList()
            ..sort();

      expect(ShiftDeviceIcons.allKinds.length, 29);
      expect(diskKinds, equals(ShiftDeviceIcons.allKinds));

      for (final kind in ShiftDeviceIcons.allKinds) {
        final path = ShiftDeviceIcons.assetPathForKind(kind);
        final svg = await rootBundle.loadString(path);
        expect(svg, contains('<svg'), reason: 'Expected valid SVG for $kind');
      }
    },
  );

  test('resolveDeviceKind maps aliases and falls back to unknown', () {
    expect(ShiftDeviceIcons.resolveDeviceKind('AP'), 'access-point');
    expect(ShiftDeviceIcons.resolveDeviceKind('wireless_ap'), 'access-point');
    expect(ShiftDeviceIcons.resolveDeviceKind('VM'), 'virtual-machine');
    expect(ShiftDeviceIcons.resolveDeviceKind('NAS'), 'storage');
    expect(ShiftDeviceIcons.resolveDeviceKind('WLC'), 'wifi-controller');
    expect(
      ShiftDeviceIcons.resolveDeviceKind('unrecognized-gadget'),
      'unknown',
    );
    expect(ShiftDeviceIcons.resolveDeviceKind(null), 'unknown');
    expect(
      ShiftDeviceIcons.assetPathForKind('not-a-real-kind'),
      'assets/icons/devices/unknown.svg',
    );
  });

  testWidgets('DeviceIconWidget renders offline and unknown badges', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildShiftTheme(Brightness.light, TargetPlatform.iOS),
        home: const Scaffold(
          body: Row(
            children: <Widget>[
              DeviceIconWidget(
                kind: 'router',
                badge: DeviceBadgeStatus.offline,
                semanticsLabel: 'Edge router',
              ),
              DeviceIconWidget(
                kind: 'switch',
                badge: DeviceBadgeStatus.unknown,
                muted: true,
              ),
              DeviceIconWidget(kind: 'unknown-type'),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('device_badge_offline')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('device_badge_unknown')),
      findsOneWidget,
    );
  });
}
