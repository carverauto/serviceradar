import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';

Color _parseCssHex(String hex) {
  final cleaned = hex.trim().replaceFirst('#', '');
  if (cleaned.length == 6) {
    return Color(int.parse('FF$cleaned', radix: 16));
  }
  if (cleaned.length == 8) {
    final rgb = cleaned.substring(0, 6);
    final alpha = cleaned.substring(6, 8);
    return Color(int.parse('$alpha$rgb', radix: 16));
  }
  throw FormatException('Bad hex: $hex');
}

double _relativeLuminance(Color color) {
  double channel(double c) =>
      c <= 0.03928 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4).toDouble();
  return 0.2126 * channel(color.r) +
      0.7152 * channel(color.g) +
      0.0722 * channel(color.b);
}

double _contrastRatio(Color a, Color b) {
  final la = _relativeLuminance(a);
  final lb = _relativeLuminance(b);
  final lighter = math.max(la, lb);
  final darker = math.min(la, lb);
  return (lighter + 0.05) / (darker + 0.05);
}

void main() {
  late Map<String, dynamic> raw;

  setUpAll(() {
    raw = jsonDecode(
      File('tool/tokens.json').readAsStringSync(),
    ) as Map<String, dynamic>;
  });

  test('ShiftColors light and dark match tool/tokens.json', () {
    final c = raw['colors'] as Map<String, dynamic>;
    for (final mode in const ['light', 'dark']) {
      final actual = mode == 'light' ? ShiftColors.light : ShiftColors.dark;
      expect(actual.canvas, _parseCssHex(c['canvas'][mode] as String));
      expect(actual.surface, _parseCssHex(c['surface'][mode] as String));
      expect(actual.raised, _parseCssHex(c['raised'][mode] as String));
      expect(actual.subtle, _parseCssHex(c['subtle'][mode] as String));
      expect(actual.selected, _parseCssHex(c['selected'][mode] as String));
      expect(actual.segment, _parseCssHex(c['segment'][mode] as String));
      expect(actual.ink, _parseCssHex(c['ink'][mode] as String));
      expect(actual.muted, _parseCssHex(c['muted'][mode] as String));
      expect(actual.line, _parseCssHex(c['line'][mode] as String));
      expect(actual.outline, _parseCssHex(c['outline'][mode] as String));
      expect(actual.brand, _parseCssHex(c['brand'][mode] as String));
      expect(actual.brandFill, _parseCssHex(c['brand_fill'][mode] as String));
      expect(actual.onBrand, _parseCssHex(c['on_brand'][mode] as String));
    }
  });

  test('ShiftFieldColors, ShiftMapColors, and ShiftChartColors match json', () {
    final f = raw['field'] as Map<String, dynamic>;
    expect(
      ShiftFieldColors.light.critical,
      _parseCssHex(f['critical']['light'] as String),
    );
    expect(
      ShiftFieldColors.dark.critical,
      _parseCssHex(f['critical']['dark'] as String),
    );
    expect(
      ShiftFieldColors.light.calm,
      _parseCssHex(f['calm']['light'] as String),
    );
    expect(
      ShiftFieldColors.dark.calm,
      _parseCssHex(f['calm']['dark'] as String),
    );
    expect(
      ShiftFieldColors.light.muted,
      _parseCssHex(f['muted']['light'] as String),
    );

    final m = raw['map'] as Map<String, dynamic>;
    expect(
      ShiftMapColors.light.land,
      _parseCssHex(m['land']['light'] as String),
    );
    expect(
      ShiftMapColors.dark.seaDeep,
      _parseCssHex(m['sea_deep']['dark'] as String),
    );

    final chart = raw['chart'] as List<dynamic>;
    expect(ShiftChartColors.count, 6);
    expect(ShiftChartColors.light.series.length, 6);
    expect(ShiftChartColors.dark.series.length, 6);
    for (var i = 0; i < chart.length; i++) {
      final entry = chart[i] as Map<String, dynamic>;
      expect(ShiftChartColors.light[i], _parseCssHex(entry['light'] as String));
      expect(ShiftChartColors.dark[i], _parseCssHex(entry['dark'] as String));
    }
  });

  test('ShiftStatusColors, ShiftSpacing, and ShiftRadii match json', () {
    final status = raw['status'] as Map<String, dynamic>;
    expect(ShiftStatusColors.light.ok.word, status['ok']['word']);
    expect(
      ShiftStatusColors.light.critical.fill,
      _parseCssHex(status['critical']['fill']['light'] as String),
    );
    expect(
      ShiftStatusColors.dark.warning.foreground,
      _parseCssHex(status['warning']['foreground']['dark'] as String),
    );
    expect(
      ShiftStatusColors.dark.unknown.background,
      _parseCssHex(status['unknown']['background']['dark'] as String),
    );

    final spacing = raw['spacing'] as Map<String, dynamic>;
    expect(ShiftSpacing.side, (spacing['side'] as num).toDouble());
    expect(
      ShiftSpacing.betweenButtons,
      (spacing['between_buttons'] as num).toDouble(),
    );
    expect(ShiftSpacing.wideSide, (spacing['wide_side'] as num).toDouble());

    final radii = raw['radius'] as Map<String, dynamic>;
    expect(ShiftRadii.bar, (radii['bar'] as num).toDouble());
    expect(ShiftRadii.surface, (radii['surface'] as num).toDouble());
    expect(ShiftRadii.sheet, (radii['sheet'] as num).toDouble());
  });

  test('ShiftTypography emits tabular figures and platform overrides', () {
    final verdictIos = ShiftTypography.narrow.verdict.toTextStyle(
      platform: TargetPlatform.iOS,
    );
    expect(verdictIos.fontSize, 42);
    expect(
      verdictIos.fontFeatures,
      contains(const FontFeature.tabularFigures()),
    );
    expect(verdictIos.fontVariations, isNotNull);

    final pageTitleIos = ShiftTypography.narrow.pageTitle.toTextStyle(
      platform: TargetPlatform.iOS,
    );
    final pageTitleAndroid = ShiftTypography.narrow.pageTitle.toTextStyle(
      platform: TargetPlatform.android,
    );
    expect(pageTitleIos.fontSize, 36);
    expect(pageTitleAndroid.fontSize, 30);

    final body = ShiftTypography.body.toTextStyle();
    expect(body.fontSize, 17);
    expect(body.fontWeight, FontWeight.w400);
    expect(body.fontFeatures, contains(const FontFeature.tabularFigures()));
  });

  test('Primary Shift foreground/background pairs meet AA contrast', () {
    for (final brightness in Brightness.values) {
      final colors = ShiftColors.forBrightness(brightness);
      final field = ShiftFieldColors.forBrightness(brightness);
      expect(
        _contrastRatio(colors.ink, colors.canvas),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        _contrastRatio(colors.ink, colors.surface),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        _contrastRatio(colors.muted, colors.surface),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        _contrastRatio(field.ink, field.critical),
        greaterThanOrEqualTo(4.5),
      );
      expect(_contrastRatio(field.ink, field.calm), greaterThanOrEqualTo(4.5));
      expect(
        _contrastRatio(colors.onBrand, colors.brandFill),
        greaterThanOrEqualTo(4.5),
      );
    }
  });

  test(
    'buildShiftTheme configures platform tap targets and palette extension',
    () {
      final iosLight = buildShiftTheme(Brightness.light, TargetPlatform.iOS);
      final androidDark = buildShiftTheme(
        Brightness.dark,
        TargetPlatform.android,
      );

      expect(iosLight.extension<ShiftPalette>()!.minTapTarget, 44.0);
      expect(androidDark.extension<ShiftPalette>()!.minTapTarget, 48.0);
      expect(iosLight.scaffoldBackgroundColor, ShiftColors.light.canvas);
      expect(androidDark.scaffoldBackgroundColor, ShiftColors.dark.canvas);
      expect(iosLight.splashFactory, NoSplash.splashFactory);
      expect(
        iosLight.filledButtonTheme.style!.shape!.resolve(const {}),
        isA<StadiumBorder>(),
      );
    },
  );
}
