import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../theme/shift_theme.dart';
import '../../widgets/shift_chrome.dart';

/// Borderless Shift top bar for large-installation pages and sub-pages.
///
/// Renders a circular `<` back button paired with either an inline pill search
/// field (matching the approved Scale mockups) or a condensed page title, with
/// optional trailing actions. Zero Material `AppBar` chrome.
class ScaleTopBar extends StatelessWidget {
  const ScaleTopBar({
    super.key,
    this.title,
    this.searchController,
    this.searchHint,
    this.searchFieldKey,
    this.onSearchChanged,
    this.onBack,
    this.backTooltip = 'Back',
    this.trailing = const <Widget>[],
    this.padding = const EdgeInsets.fromLTRB(
      ShiftSpacing.side,
      ShiftSpacing.small,
      ShiftSpacing.side,
      ShiftSpacing.small,
    ),
  }) : assert(
         title != null || searchController != null,
         'ScaleTopBar requires either title or searchController.',
       );

  final String? title;
  final TextEditingController? searchController;
  final String? searchHint;
  final Key? searchFieldKey;
  final ValueChanged<String>? onSearchChanged;
  final VoidCallback? onBack;
  final String backTooltip;
  final List<Widget> trailing;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final controller = searchController;
    final middleGap = controller != null ? 10.0 : ShiftSpacing.medium;

    return SafeArea(
      bottom: false,
      child: Padding(
        padding: padding,
        child: Row(
          children: <Widget>[
            ShiftCircleButton(
              icon: Icons.chevron_left_rounded,
              tooltip: backTooltip,
              onPressed: onBack ?? () => Navigator.of(context).maybePop(),
            ),
            SizedBox(width: middleGap),
            Expanded(
              child: controller != null
                  ? KeyedSubtree(
                      key: searchFieldKey,
                      child: ShiftPillSearchField(
                        controller: controller,
                        hintText: searchHint ?? 'Search',
                        onChanged: onSearchChanged,
                      ),
                    )
                  : Semantics(
                      header: true,
                      child: Text(
                        title!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ShiftTypography.narrow.pageTitle.toTextStyle(
                          color: palette.colors.ink,
                          platform: palette.platform,
                        ),
                      ),
                    ),
            ),
            for (final action in trailing) ...<Widget>[
              const SizedBox(width: ShiftSpacing.small),
              action,
            ],
          ],
        ),
      ),
    );
  }
}

/// Compact two-swatch legend for [ScaleDualBar] comparisons
/// (`[blue pill] now  [grey pill] usual/yesterday`).
class ScaleComparisonLegend extends StatelessWidget {
  const ScaleComparisonLegend({
    super.key,
    this.nowLabel = 'now',
    this.baselineLabel = 'usual',
    this.nowColor,
    this.baselineColor,
  });

  final String nowLabel;
  final String baselineLabel;
  final Color? nowColor;
  final Color? baselineColor;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final labelStyle = ShiftTypography.caption.toTextStyle(
      color: palette.colors.muted,
      platform: palette.platform,
    );
    final activeColor = nowColor ?? palette.chart[0];
    final refColor = baselineColor ?? palette.status.unknown.fill;

    return Semantics(
      label: '$nowLabel compared to $baselineLabel',
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Container(
            width: 11,
            height: 7,
            decoration: BoxDecoration(
              color: activeColor,
              borderRadius: BorderRadius.circular(3.5),
            ),
          ),
          const SizedBox(width: 5),
          Text(nowLabel, style: labelStyle),
          const SizedBox(width: 10),
          Container(
            width: 11,
            height: 4.5,
            decoration: BoxDecoration(
              color: refColor,
              borderRadius: BorderRadius.circular(2.5),
            ),
          ),
          const SizedBox(width: 5),
          Text(baselineLabel, style: labelStyle),
        ],
      ),
    );
  }
}

/// Dual horizontal bar comparing a current value (`now`, blue) over a
/// reference value (`usual` / `yesterday`, grey) on the same linear scale.
class ScaleDualBar extends StatelessWidget {
  const ScaleDualBar({
    super.key,
    required this.nowValue,
    required this.baselineValue,
    this.maxValue,
    this.width = 58,
    this.nowColor,
    this.baselineColor,
  });

  final double nowValue;
  final double baselineValue;
  final double? maxValue;
  final double width;
  final Color? nowColor;
  final Color? baselineColor;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final safeNow = math.max(0.0, nowValue.isNaN ? 0.0 : nowValue);
    final safeBaseline = math.max(
      0.0,
      baselineValue.isNaN ? 0.0 : baselineValue,
    );
    final scaleMax = math.max(
      maxValue ?? math.max(safeNow, safeBaseline),
      1e-6,
    );

    final nowWidth = safeNow <= 0
        ? (safeBaseline > 0 ? 2.0 : 0.0)
        : (safeNow / scaleMax * width).clamp(3.0, width);
    final baselineWidth = safeBaseline <= 0
        ? 0.0
        : (safeBaseline / scaleMax * width).clamp(3.0, width);

    return SizedBox(
      key: const ValueKey<String>('scale_dual_bar'),
      width: width,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Container(
            width: nowWidth,
            height: 6,
            decoration: BoxDecoration(
              color: nowColor ?? palette.chart[0],
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(height: 3),
          Container(
            width: baselineWidth,
            height: 4.5,
            decoration: BoxDecoration(
              color: baselineColor ?? palette.status.unknown.fill,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
        ],
      ),
    );
  }
}

/// Section header row with bold condensed title on the left and an optional
/// trailing widget (e.g. [ScaleComparisonLegend] or filter pill) on the right.
class ScaleSectionHeaderRow extends StatelessWidget {
  const ScaleSectionHeaderRow({super.key, required this.title, this.trailing});

  final String title;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        ShiftSpacing.side,
        ShiftSpacing.aboveSection,
        ShiftSpacing.side,
        ShiftSpacing.small,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          Expanded(
            child: Semantics(
              header: true,
              child: Text(
                title,
                style: ShiftTypography.narrow.section.toTextStyle(
                  color: palette.colors.ink,
                  platform: palette.platform,
                ),
              ),
            ),
          ),
          if (trailing != null) ...<Widget>[
            const SizedBox(width: ShiftSpacing.small),
            trailing!,
          ],
        ],
      ),
    );
  }
}
