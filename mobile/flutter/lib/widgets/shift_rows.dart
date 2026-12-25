import 'package:material_ui/material_ui.dart';

import '../theme/shift_theme.dart';

/// Trailing affordance rules for [ShiftRow].
enum ShiftTrailing { chevron, caret, none }

/// Condensed section heading with optional trailing action widget.
class ShiftSectionHeader extends StatelessWidget {
  const ShiftSectionHeader({
    super.key,
    required this.title,
    this.trailing,
    this.padding = const EdgeInsets.fromLTRB(
      ShiftSpacing.side,
      ShiftSpacing.aboveSection,
      ShiftSpacing.side,
      ShiftSpacing.small,
    ),
  });

  final String title;
  final Widget? trailing;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Padding(
      padding: padding,
      child: Row(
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

/// 1px hairline divider aligned with Shift line tokens.
class ShiftHairlineDivider extends StatelessWidget {
  const ShiftHairlineDivider({
    super.key,
    this.indent = ShiftSpacing.side,
    this.endIndent = 0,
  });

  final double indent;
  final double endIndent;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Divider(
      height: 1,
      thickness: 1,
      indent: indent,
      endIndent: endIndent,
      color: palette.colors.line,
    );
  }
}

/// Standard Shift list row (56–68pt height).
///
/// Missing values, empty strings, or lone placeholder dashes (`-`, `—`) are
/// omitted rather than rendered.
class ShiftRow extends StatelessWidget {
  const ShiftRow({
    super.key,
    required this.title,
    this.subtitle,
    this.value,
    this.leading,
    this.trailing = ShiftTrailing.none,
    this.onTap,
    this.middleEllipsisTitle = false,
    this.semanticsLabel,
    this.padding = const EdgeInsets.symmetric(
      horizontal: ShiftSpacing.side,
      vertical: 12,
    ),
  });

  final String title;
  final String? subtitle;
  final String? value;
  final Widget? leading;
  final ShiftTrailing trailing;
  final VoidCallback? onTap;
  final bool middleEllipsisTitle;
  final String? semanticsLabel;
  final EdgeInsetsGeometry padding;

  static String? _sanitizeDisplayValue(String? raw) {
    if (raw == null) return null;
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed == '-' || trimmed == '—') {
      return null;
    }
    return trimmed;
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final displayValue = _sanitizeDisplayValue(value);
    final displaySubtitle = _sanitizeDisplayValue(subtitle);

    final titleStyle = ShiftTypography.body.toTextStyle(
      color: palette.colors.ink,
      platform: palette.platform,
    );
    final subtitleStyle = ShiftTypography.detail.toTextStyle(
      color: palette.colors.muted,
      platform: palette.platform,
    );

    final content = ConstrainedBox(
      constraints: BoxConstraints(minHeight: displaySubtitle != null ? 68 : 56),
      child: Padding(
        padding: padding,
        child: Row(
          children: <Widget>[
            if (leading != null) ...<Widget>[
              leading!,
              const SizedBox(width: ShiftSpacing.medium),
            ],
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  middleEllipsisTitle
                      ? MiddleEllipsisText(title, style: titleStyle)
                      : Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: titleStyle,
                        ),
                  if (displaySubtitle != null) ...<Widget>[
                    const SizedBox(height: 2),
                    Text(
                      displaySubtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: subtitleStyle,
                    ),
                  ],
                ],
              ),
            ),
            if (displayValue != null) ...<Widget>[
              const SizedBox(width: ShiftSpacing.small),
              Text(
                displayValue,
                style: ShiftTypography.narrow.rowFigure.toTextStyle(
                  color: palette.colors.muted,
                  platform: palette.platform,
                ),
              ),
            ],
            if (trailing != ShiftTrailing.none) ...<Widget>[
              const SizedBox(width: ShiftSpacing.xsmall),
              Icon(
                trailing == ShiftTrailing.chevron
                    ? Icons.chevron_right_rounded
                    : Icons.expand_more_rounded,
                size: 20,
                color: palette.colors.muted,
              ),
            ],
          ],
        ),
      ),
    );

    final row = onTap == null
        ? content
        : InkWell(
            onTap: onTap,
            splashColor: palette.colors.selected,
            highlightColor: palette.colors.selected,
            child: content,
          );

    if (semanticsLabel == null) return row;
    return Semantics(label: semanticsLabel, button: onTap != null, child: row);
  }
}

/// Summary breakdown row showing a label, proportional bar, and tabular count.
class ShiftGroupRow extends StatelessWidget {
  const ShiftGroupRow({
    super.key,
    required this.label,
    required this.count,
    required this.fraction,
    this.barColor,
    this.trailing = ShiftTrailing.none,
    this.onTap,
    this.padding = const EdgeInsets.symmetric(
      horizontal: ShiftSpacing.side,
      vertical: 12,
    ),
  });

  final String label;
  final int count;
  final double fraction;
  final Color? barColor;
  final ShiftTrailing trailing;
  final VoidCallback? onTap;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final clamped = fraction.isNaN ? 0.0 : fraction.clamp(0.0, 1.0);
    final effectiveColor = barColor ?? palette.colors.brandFill;

    final content = ConstrainedBox(
      constraints: BoxConstraints(minHeight: palette.minTapTarget),
      child: Padding(
        padding: padding,
        child: Row(
          children: <Widget>[
            Expanded(
              flex: 5,
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: ShiftTypography.body.toTextStyle(
                  color: palette.colors.ink,
                  platform: palette.platform,
                ),
              ),
            ),
            const SizedBox(width: ShiftSpacing.small),
            Expanded(
              flex: 4,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(ShiftRadii.bar),
                child: SizedBox(
                  height: 6,
                  child: Stack(
                    fit: StackFit.expand,
                    children: <Widget>[
                      ColoredBox(color: palette.colors.subtle),
                      FractionallySizedBox(
                        alignment: Alignment.centerLeft,
                        widthFactor: clamped,
                        child: ColoredBox(
                          key: const ValueKey<String>('shift_group_bar_fill'),
                          color: effectiveColor,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(width: ShiftSpacing.small),
            SizedBox(
              width: 44,
              child: Text(
                '$count',
                textAlign: TextAlign.right,
                style: ShiftTypography.narrow.rowFigure.toTextStyle(
                  color: palette.colors.ink,
                  platform: palette.platform,
                ),
              ),
            ),
            if (trailing != ShiftTrailing.none) ...<Widget>[
              const SizedBox(width: ShiftSpacing.xsmall),
              Icon(
                trailing == ShiftTrailing.chevron
                    ? Icons.chevron_right_rounded
                    : Icons.expand_more_rounded,
                size: 20,
                color: palette.colors.muted,
              ),
            ],
          ],
        ),
      ),
    );

    if (onTap == null) return content;
    return InkWell(
      onTap: onTap,
      splashColor: palette.colors.selected,
      highlightColor: palette.colors.selected,
      child: content,
    );
  }
}

/// Renders a single line of text with middle ellipsis truncation (`head…tail`)
/// so both the leading prefix and trailing domain/suffix remain readable for
/// long hostnames.
class MiddleEllipsisText extends StatelessWidget {
  const MiddleEllipsisText(
    this.text, {
    super.key,
    this.style,
    this.textAlign = TextAlign.start,
  });

  final String text;
  final TextStyle? style;
  final TextAlign textAlign;

  static const String ellipsis = '\u2026';

  @override
  Widget build(BuildContext context) {
    final defaultStyle = DefaultTextStyle.of(context).style;
    final effectiveStyle = style == null
        ? defaultStyle
        : defaultStyle.merge(style);
    final textDirection = Directionality.of(context);
    final textScaler = MediaQuery.textScalerOf(context);

    return LayoutBuilder(
      builder: (context, constraints) {
        final maxWidth = constraints.maxWidth;
        if (!maxWidth.isFinite || maxWidth <= 0) {
          return Text(
            text,
            style: effectiveStyle,
            maxLines: 1,
            softWrap: false,
            textAlign: textAlign,
          );
        }

        final display = truncateMiddle(
          text: text,
          style: effectiveStyle,
          maxWidth: maxWidth,
          textDirection: textDirection,
          textScaler: textScaler,
        );

        return Semantics(
          label: text,
          child: ExcludeSemantics(
            child: Text(
              display,
              style: effectiveStyle,
              maxLines: 1,
              softWrap: false,
              textAlign: textAlign,
            ),
          ),
        );
      },
    );
  }

  /// Computes the longest `head…tail` variant of [text] that fits inside
  /// [maxWidth] using [TextPainter].
  static String truncateMiddle({
    required String text,
    required TextStyle style,
    required double maxWidth,
    required TextDirection textDirection,
    TextScaler textScaler = TextScaler.noScaling,
  }) {
    final usableWidth = maxWidth > 2.0 ? maxWidth - 2.0 : maxWidth;
    bool fits(String candidate) {
      final painter = TextPainter(
        text: TextSpan(text: candidate, style: style),
        maxLines: 1,
        textDirection: textDirection,
        textScaler: textScaler,
      )..layout();
      final width = painter.width;
      painter.dispose();
      return width <= usableWidth;
    }

    if (text.isEmpty || fits(text)) {
      return text;
    }

    final runes = text.runes.toList();
    if (runes.length <= 2) {
      return ellipsis;
    }

    var low = 1;
    var high = runes.length - 1;
    var best = ellipsis;

    while (low <= high) {
      final keep = (low + high) ~/ 2;
      final headCount = (keep + 1) ~/ 2;
      final tailCount = keep - headCount;
      final head = String.fromCharCodes(runes.sublist(0, headCount));
      final tail = tailCount > 0
          ? String.fromCharCodes(runes.sublist(runes.length - tailCount))
          : '';
      final candidate = '$head$ellipsis$tail';
      if (fits(candidate)) {
        best = candidate;
        low = keep + 1;
      } else {
        high = keep - 1;
      }
    }

    return best;
  }
}
