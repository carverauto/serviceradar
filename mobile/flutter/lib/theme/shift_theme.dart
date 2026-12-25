import 'package:material_ui/material_ui.dart';

import 'tokens.g.dart';

export 'tokens.g.dart';

/// Theme extension carrying the complete Shift token palette for the active
/// [Brightness] and [TargetPlatform].
@immutable
class ShiftPalette extends ThemeExtension<ShiftPalette> {
  const ShiftPalette({
    required this.colors,
    required this.field,
    required this.map,
    required this.chart,
    required this.status,
    required this.brightness,
    required this.platform,
    required this.redWash,
    required this.amberWash,
  });

  factory ShiftPalette.fromBrightness(
    Brightness brightness,
    TargetPlatform platform,
  ) {
    final colors = ShiftColors.forBrightness(brightness);
    final status = ShiftStatusColors.forBrightness(brightness);
    final isDark = brightness == Brightness.dark;
    return ShiftPalette(
      colors: colors,
      field: ShiftFieldColors.forBrightness(brightness),
      map: ShiftMapColors.forBrightness(brightness),
      chart: ShiftChartColors.forBrightness(brightness),
      status: status,
      brightness: brightness,
      platform: platform,
      redWash: Color.alphaBlend(
        status.critical.fill.withValues(alpha: isDark ? 0.16 : 0.08),
        colors.surface,
      ),
      amberWash: Color.alphaBlend(
        status.warning.fill.withValues(alpha: isDark ? 0.16 : 0.10),
        colors.surface,
      ),
    );
  }

  final ShiftColors colors;
  final ShiftFieldColors field;
  final ShiftMapColors map;
  final ShiftChartColors chart;
  final ShiftStatusColors status;
  final Brightness brightness;
  final TargetPlatform platform;
  final Color redWash;
  final Color amberWash;

  /// Minimum interactive tap target per platform guidelines:
  /// 44pt on Apple platforms, 48dp on Android and other platforms.
  double get minTapTarget => switch (platform) {
    TargetPlatform.iOS || TargetPlatform.macOS => 44.0,
    _ => 48.0,
  };

  /// Horizontal screen gutter matching Shift spacing tokens.
  double sidePadding(double viewportWidth) =>
      viewportWidth >= 720 ? ShiftSpacing.wideSide : ShiftSpacing.side;

  /// Returns the active [ShiftPalette] from the widget tree, falling back to
  /// theme brightness/platform if the extension was not registered.
  static ShiftPalette of(BuildContext context) {
    final theme = Theme.of(context);
    return theme.extension<ShiftPalette>() ??
        ShiftPalette.fromBrightness(theme.brightness, theme.platform);
  }

  @override
  ShiftPalette copyWith({
    ShiftColors? colors,
    ShiftFieldColors? field,
    ShiftMapColors? map,
    ShiftChartColors? chart,
    ShiftStatusColors? status,
    Brightness? brightness,
    TargetPlatform? platform,
    Color? redWash,
    Color? amberWash,
  }) {
    return ShiftPalette(
      colors: colors ?? this.colors,
      field: field ?? this.field,
      map: map ?? this.map,
      chart: chart ?? this.chart,
      status: status ?? this.status,
      brightness: brightness ?? this.brightness,
      platform: platform ?? this.platform,
      redWash: redWash ?? this.redWash,
      amberWash: amberWash ?? this.amberWash,
    );
  }

  @override
  ShiftPalette lerp(covariant ThemeExtension<ShiftPalette>? other, double t) {
    if (other is! ShiftPalette) return this;
    return ShiftPalette(
      colors: t < 0.5 ? colors : other.colors,
      field: t < 0.5 ? field : other.field,
      map: t < 0.5 ? map : other.map,
      chart: t < 0.5 ? chart : other.chart,
      status: t < 0.5 ? status : other.status,
      brightness: t < 0.5 ? brightness : other.brightness,
      platform: t < 0.5 ? platform : other.platform,
      redWash: Color.lerp(redWash, other.redWash, t) ?? redWash,
      amberWash: Color.lerp(amberWash, other.amberWash, t) ?? amberWash,
    );
  }
}

/// Builds the ServiceRadar Shift [ThemeData] for [brightness] and [platform].
ThemeData buildShiftTheme(Brightness brightness, TargetPlatform platform) {
  final palette = ShiftPalette.fromBrightness(brightness, platform);
  final colors = palette.colors;
  final status = palette.status;
  final minTap = palette.minTapTarget;
  final isApple =
      platform == TargetPlatform.iOS || platform == TargetPlatform.macOS;

  final colorScheme = ColorScheme(
    brightness: brightness,
    primary: colors.brand,
    onPrimary: colors.onBrand,
    primaryContainer: status.ok.background,
    onPrimaryContainer: status.ok.foreground,
    secondary: colors.ink,
    onSecondary: colors.surface,
    secondaryContainer: colors.subtle,
    onSecondaryContainer: colors.ink,
    tertiary: status.warning.foreground,
    onTertiary: colors.surface,
    tertiaryContainer: status.warning.background,
    onTertiaryContainer: status.warning.foreground,
    error: status.critical.fill,
    onError: palette.field.ink,
    errorContainer: status.critical.background,
    onErrorContainer: status.critical.foreground,
    surface: colors.surface,
    onSurface: colors.ink,
    surfaceContainerLowest: colors.canvas,
    surfaceContainerLow: colors.canvas,
    surfaceContainer: colors.surface,
    surfaceContainerHigh: colors.raised,
    surfaceContainerHighest: colors.subtle,
    onSurfaceVariant: colors.muted,
    outline: colors.outline,
    outlineVariant: colors.line,
    shadow: Colors.black.withValues(alpha: 0.16),
    scrim: Colors.black.withValues(alpha: 0.45),
    inverseSurface: colors.ink,
    onInverseSurface: colors.surface,
    inversePrimary: colors.brandFill,
  );

  final textTheme = TextTheme(
    displayLarge: ShiftTypography.narrow.verdict.toTextStyle(
      color: colors.ink,
      platform: platform,
    ),
    displayMedium: ShiftTypography.narrow.pageTitle.toTextStyle(
      color: colors.ink,
      platform: platform,
    ),
    displaySmall: ShiftTypography.metric.toTextStyle(
      color: colors.ink,
      platform: platform,
    ),
    headlineLarge: ShiftTypography.narrow.alertTitle.toTextStyle(
      color: colors.ink,
      platform: platform,
    ),
    headlineMedium: ShiftTypography.narrow.sheetTitle.toTextStyle(
      color: colors.ink,
      platform: platform,
    ),
    headlineSmall: ShiftTypography.narrow.bandTitle.toTextStyle(
      color: colors.ink,
      platform: platform,
    ),
    titleLarge: ShiftTypography.title.toTextStyle(
      color: colors.ink,
      platform: platform,
    ),
    titleMedium: ShiftTypography.heading.toTextStyle(
      color: colors.ink,
      platform: platform,
    ),
    titleSmall: ShiftTypography.label.toTextStyle(
      color: colors.ink,
      platform: platform,
    ),
    bodyLarge: ShiftTypography.body.toTextStyle(
      color: colors.ink,
      platform: platform,
    ),
    bodyMedium: ShiftTypography.detail.toTextStyle(
      color: colors.muted,
      platform: platform,
    ),
    bodySmall: ShiftTypography.caption.toTextStyle(
      color: colors.muted,
      platform: platform,
    ),
    labelLarge: ShiftTypography.button.toTextStyle(
      color: colors.ink,
      platform: platform,
    ),
    labelMedium: ShiftTypography.label.toTextStyle(
      color: colors.muted,
      platform: platform,
    ),
    labelSmall: ShiftTypography.caption.toTextStyle(
      color: colors.muted,
      platform: platform,
    ),
  );

  final pillShape = const StadiumBorder();
  final buttonTextStyle = ShiftTypography.button.toTextStyle(
    platform: platform,
  );
  const buttonPadding = EdgeInsets.symmetric(
    horizontal: ShiftSpacing.side,
    vertical: 12,
  );

  return ThemeData(
    useMaterial3: true,
    brightness: brightness,
    platform: platform,
    colorScheme: colorScheme,
    scaffoldBackgroundColor: colors.canvas,
    canvasColor: colors.canvas,
    cardColor: colors.surface,
    dividerColor: colors.line,
    textTheme: textTheme,
    splashFactory: isApple ? NoSplash.splashFactory : InkRipple.splashFactory,
    highlightColor: colors.selected,
    hoverColor: colors.selected,
    focusColor: colors.selected,
    appBarTheme: AppBarTheme(
      backgroundColor: colors.canvas,
      foregroundColor: colors.ink,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: isApple,
      titleTextStyle: ShiftTypography.heading.toTextStyle(
        color: colors.ink,
        platform: platform,
      ),
    ),
    dividerTheme: DividerThemeData(color: colors.line, thickness: 1, space: 1),
    cardTheme: CardThemeData(
      color: colors.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(ShiftRadii.surface),
      ),
    ),
    listTileTheme: ListTileThemeData(
      minTileHeight: 56,
      iconColor: colors.muted,
      textColor: colors.ink,
      contentPadding: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: colors.brandFill,
        foregroundColor: colors.onBrand,
        shape: pillShape,
        minimumSize: Size(minTap, minTap),
        padding: buttonPadding,
        textStyle: buttonTextStyle,
        elevation: 0,
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: colors.ink,
        side: BorderSide(color: colors.outline, width: 1),
        shape: pillShape,
        minimumSize: Size(minTap, minTap),
        padding: buttonPadding,
        textStyle: buttonTextStyle,
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: colors.brand,
        shape: pillShape,
        minimumSize: Size(minTap, minTap),
        padding: const EdgeInsets.symmetric(
          horizontal: ShiftSpacing.medium,
          vertical: 10,
        ),
        textStyle: buttonTextStyle,
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        minimumSize: Size(minTap, minTap),
        foregroundColor: colors.ink,
      ),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: colors.surface,
      surfaceTintColor: Colors.transparent,
      modalBackgroundColor: colors.surface,
      elevation: 0,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(ShiftRadii.sheet),
        ),
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: colors.ink,
      contentTextStyle: ShiftTypography.detail.toTextStyle(
        color: colors.surface,
        platform: platform,
      ),
      behavior: SnackBarBehavior.floating,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(ShiftRadii.control),
      ),
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(
      color: colors.brand,
      linearTrackColor: colors.subtle,
    ),
    extensions: <ThemeExtension<dynamic>>[palette],
  );
}
