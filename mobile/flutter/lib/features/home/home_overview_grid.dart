import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';

/// Data model for one cell inside [HomeCountTripletGrid].
class HomeCountCellData {
  const HomeCountCellData({
    required this.label,
    required this.value,
    required this.caption,
    required this.isWarning,
    this.onTap,
  });

  final String label;
  final String value;
  final String caption;
  final bool isWarning;
  final VoidCallback? onTap;
}

/// Three-column Shift summary count grid used on Home Variant A.
class HomeCountTripletGrid extends StatelessWidget {
  const HomeCountTripletGrid({super.key, required this.items});

  final List<HomeCountCellData> items;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Row(
      children: <Widget>[
        for (var i = 0; i < items.length; i++) ...<Widget>[
          if (i > 0) const SizedBox(width: ShiftSpacing.small),
          Expanded(
            child: Material(
              color: palette.colors.surface,
              borderRadius: BorderRadius.circular(ShiftRadii.surface),
              child: InkWell(
                onTap: items[i].onTap,
                borderRadius: BorderRadius.circular(ShiftRadii.surface),
                child: Container(
                  padding: const EdgeInsets.all(ShiftSpacing.medium),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(ShiftRadii.surface),
                    border: Border.all(
                      color: items[i].isWarning
                          ? palette.status.warning.fill.withValues(alpha: 0.45)
                          : palette.colors.line,
                      width: 1,
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        items[i].label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ShiftTypography.label.toTextStyle(
                          color: palette.colors.muted,
                          platform: palette.platform,
                        ),
                      ),
                      const SizedBox(height: ShiftSpacing.xsmall),
                      Text(
                        items[i].value,
                        style: ShiftTypography.narrow.dayFigure.toTextStyle(
                          color: palette.colors.ink,
                          platform: palette.platform,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        items[i].caption,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ShiftTypography.caption.toTextStyle(
                          color: items[i].isWarning
                              ? palette.status.warning.foreground
                              : palette.colors.muted,
                          platform: palette.platform,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}
