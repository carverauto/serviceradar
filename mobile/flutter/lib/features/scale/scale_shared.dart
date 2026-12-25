import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../../theme/shift_theme.dart';
import '../../widgets/shift_rows.dart';
import '../../widgets/shift_states.dart';

export 'scale_expandable_group.dart';
export 'scale_shift_chrome.dart';

/// Largest group size across [groups], at least 1, for proportional bars.
int scaleMaxGroupCount<T>(Iterable<List<T>> groups) {
  var max = 1;
  for (final group in groups) {
    if (group.length > max) max = group.length;
  }
  return max;
}

/// Empty state shown when a search query filters every row out.
class ScaleNoMatchesView extends StatelessWidget {
  const ScaleNoMatchesView({super.key, required this.query});

  final String query;

  @override
  Widget build(BuildContext context) => ShiftEmptyView(
    title: 'No matches',
    message: 'Nothing here matches "${query.trim()}".',
    icon: Icons.search_off_rounded,
  );
}

final NumberFormat _decimalFormat = NumberFormat.decimalPattern('en_US');

/// Formats an integer with thousands separators (e.g. `1240` -> `1,240`).
String formatScaleCount(int value) => _decimalFormat.format(value);

/// Formats a UTC or local [DateTime] as zero-padded `HH:mm`.
String formatScaleHourMinute(DateTime time) {
  final hh = time.hour.toString().padLeft(2, '0');
  final mm = time.minute.toString().padLeft(2, '0');
  return '$hh:$mm';
}

/// Formats a concise relative age string (e.g. `14m ago`, `3h ago`, `2d ago`).
String formatScaleAge(DateTime? time, DateTime now) {
  if (time == null) return '';
  final diff = now.toUtc().difference(time.toUtc());
  if (diff.isNegative || diff.inMinutes < 1) return 'just now';
  if (diff.inMinutes < 60) return '${diff.inMinutes}m ago';
  if (diff.inHours < 48) return '${diff.inHours}h ago';
  return '${diff.inDays}d ago';
}

/// Shared headline sentence showing true counts with grey unknowns notes
/// directly beneath.
class ScaleHeadline extends StatelessWidget {
  const ScaleHeadline({
    super.key,
    required this.headline,
    this.unknownsNotes = const <String>[],
    this.detail,
    this.accentColor,
    this.padding = const EdgeInsets.fromLTRB(
      ShiftSpacing.side,
      ShiftSpacing.small,
      ShiftSpacing.side,
      ShiftSpacing.small,
    ),
  });

  final String headline;
  final List<String> unknownsNotes;
  final String? detail;
  final Color? accentColor;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final visibleNotes = unknownsNotes
        .map((n) => n.trim())
        .where((n) => n.isNotEmpty)
        .toList();

    return Padding(
      padding: padding,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Semantics(
            header: true,
            child: Text(
              headline,
              key: const ValueKey<String>('scale_headline_text'),
              style: ShiftTypography.narrow.pageTitle.toTextStyle(
                color: accentColor ?? palette.colors.ink,
                platform: palette.platform,
              ),
            ),
          ),
          if (detail != null && detail!.trim().isNotEmpty) ...<Widget>[
            const SizedBox(height: ShiftSpacing.xsmall),
            Text(
              detail!,
              style: ShiftTypography.detail.toTextStyle(
                color: palette.colors.muted,
                platform: palette.platform,
              ),
            ),
          ],
          for (final note in visibleNotes) ...<Widget>[
            const SizedBox(height: ShiftSpacing.xsmall),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.only(top: 3),
                  child: Icon(
                    Icons.help_outline_rounded,
                    size: 14,
                    color: palette.status.unknown.foreground,
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    note,
                    style: ShiftTypography.caption.toTextStyle(
                      color: palette.status.unknown.foreground,
                      platform: palette.platform,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// Non-interactive summary row with NO trailing glyph (no caret, no chevron).
class ScaleSummaryRow extends StatelessWidget {
  const ScaleSummaryRow({
    super.key,
    required this.title,
    this.subtitle,
    this.value,
    this.leading,
    this.padding = const EdgeInsets.symmetric(
      horizontal: ShiftSpacing.side,
      vertical: 12,
    ),
  });

  final String title;
  final String? subtitle;
  final String? value;
  final Widget? leading;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    return ShiftRow(
      title: title,
      subtitle: subtitle,
      value: value,
      leading: leading,
      trailing: ShiftTrailing.none,
      padding: padding,
      semanticsLabel: <String>[
        title,
        if (subtitle != null && subtitle!.isNotEmpty) subtitle!,
        if (value != null && value!.isNotEmpty) value!,
      ].join(', '),
    );
  }
}

/// Group row displaying a label, proportional bar, and figure where the figure,
/// bar fill fraction, and caller sort order are derived from the same number.
class ScaleMetricBarRow extends StatelessWidget {
  const ScaleMetricBarRow({
    super.key,
    required this.label,
    this.subtitle,
    required this.value,
    required this.maxValue,
    required this.formattedValue,
    this.barColor,
    this.trailing = ShiftTrailing.none,
    this.onTap,
    this.leading,
    this.valueWidth = 76,
    this.padding = const EdgeInsets.symmetric(
      horizontal: ShiftSpacing.side,
      vertical: 10,
    ),
  });

  final String label;
  final String? subtitle;
  final double value;
  final double maxValue;
  final String formattedValue;
  final Color? barColor;
  final ShiftTrailing trailing;
  final VoidCallback? onTap;
  final Widget? leading;
  final double valueWidth;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final rawFraction = maxValue <= 0 ? 0.0 : value / maxValue;
    final clamped = rawFraction.isNaN ? 0.0 : rawFraction.clamp(0.0, 1.0);
    final effectiveBarColor = barColor ?? palette.colors.brandFill;

    final content = ConstrainedBox(
      constraints: BoxConstraints(minHeight: palette.minTapTarget),
      child: Padding(
        padding: padding,
        child: Row(
          children: <Widget>[
            if (leading != null) ...<Widget>[
              leading!,
              const SizedBox(width: ShiftSpacing.small),
            ],
            Expanded(
              flex: 5,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ShiftTypography.body.toTextStyle(
                      color: palette.colors.ink,
                      platform: palette.platform,
                    ),
                  ),
                  if (subtitle != null && subtitle!.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 2),
                    Text(
                      subtitle!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ShiftTypography.caption.toTextStyle(
                        color: palette.colors.muted,
                        platform: palette.platform,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: ShiftSpacing.small),
            Expanded(
              flex: 3,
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
                          key: const ValueKey<String>('scale_metric_bar_fill'),
                          color: effectiveBarColor,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(width: ShiftSpacing.small),
            SizedBox(
              width: valueWidth,
              child: Text(
                formattedValue,
                textAlign: TextAlign.right,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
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

/// Timeline axis whose `"now"` label sits aligned exactly with the right end
/// of the timeline track, 20pt from the viewport's right edge.
class AlignedTimelineAxis extends StatelessWidget {
  const AlignedTimelineAxis({
    super.key,
    required this.startLabel,
    this.middleLabel,
    this.endLabel = 'now',
    this.horizontalPadding = ShiftSpacing.side,
    this.showTrack = false,
  });

  final String startLabel;
  final String? middleLabel;
  final String endLabel;

  /// Defaults to [ShiftSpacing.side] (20pt) so `"now"` sits exactly 20pt from
  /// the right edge of the parent.
  final double horizontalPadding;
  final bool showTrack;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final labelStyle = ShiftTypography.caption.toTextStyle(
      color: palette.colors.muted,
      platform: palette.platform,
    );

    return Padding(
      key: const ValueKey<String>('scale_aligned_timeline_axis'),
      padding: EdgeInsets.symmetric(horizontal: horizontalPadding),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (showTrack)
            Container(
              height: 1,
              width: double.infinity,
              color: palette.colors.line,
            ),
          const SizedBox(height: 4),
          Row(
            children: <Widget>[
              Text(startLabel, style: labelStyle),
              if (middleLabel != null) ...<Widget>[
                const Spacer(),
                Text(middleLabel!, style: labelStyle),
              ],
              const Spacer(),
              Text(
                endLabel,
                key: const ValueKey<String>('scale_timeline_now_label'),
                textAlign: TextAlign.right,
                style: labelStyle.copyWith(fontWeight: FontWeight.w600),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Compact pill chip selector shared by scale pages for grouping / time range.
class ScaleFilterBar<T> extends StatelessWidget {
  const ScaleFilterBar({
    super.key,
    required this.options,
    required this.selected,
    required this.labelOf,
    required this.onSelected,
  });

  final List<T> options;
  final T selected;
  final String Function(T option) labelOf;
  final ValueChanged<T> onSelected;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(
        horizontal: ShiftSpacing.side,
        vertical: ShiftSpacing.small,
      ),
      child: Row(
        children: <Widget>[
          for (var i = 0; i < options.length; i++) ...<Widget>[
            if (i > 0) const SizedBox(width: ShiftSpacing.small),
            ChoiceChip(
              label: Text(labelOf(options[i])),
              selected: options[i] == selected,
              onSelected: (_) => onSelected(options[i]),
              selectedColor: palette.colors.ink,
              labelStyle: ShiftTypography.label.toTextStyle(
                color: options[i] == selected
                    ? palette.colors.surface
                    : palette.colors.ink,
                platform: palette.platform,
              ),
              side: BorderSide(
                color: options[i] == selected
                    ? palette.colors.ink
                    : palette.colors.outline,
              ),
              shape: const StadiumBorder(),
              showCheckmark: false,
              visualDensity: VisualDensity.compact,
            ),
          ],
        ],
      ),
    );
  }
}

/// Subtle tonal card wrapper for list sections on scale pages.
class ScaleSectionSurface extends StatelessWidget {
  const ScaleSectionSurface({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return ColoredBox(
      color: palette.colors.surface,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
  }
}
