import 'dart:ui';

import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';

/// Borderless giant condensed page title header matching the Shift mockups
/// (no Material AppBar chrome).
class ShiftPageHeader extends StatelessWidget {
  const ShiftPageHeader({
    super.key,
    required this.title,
    this.trailing = const <Widget>[],
    this.padding,
  });

  final String title;
  final List<Widget> trailing;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Padding(
      padding:
          padding ??
          const EdgeInsets.fromLTRB(
            ShiftSpacing.side,
            ShiftSpacing.medium,
            ShiftSpacing.side,
            ShiftSpacing.small,
          ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          Expanded(
            child: Text(
              title,
              style: ShiftTypography.narrow.pageTitle.toTextStyle(
                color: palette.colors.ink,
                platform: palette.platform,
              ),
            ),
          ),
          for (var i = 0; i < trailing.length; i++) ...<Widget>[
            if (i > 0) const SizedBox(width: ShiftSpacing.small),
            trailing[i],
          ],
        ],
      ),
    );
  }
}

/// Circular icon button used in Shift headers (back, search, filter, profile,
/// history, overflow). Supports both canvas and solid colored field backgrounds.
class ShiftCircleButton extends StatelessWidget {
  const ShiftCircleButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.onField = false,
    this.size = 44,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  final bool onField;
  final double size;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final bg = onField ? palette.field.selected : palette.colors.subtle;
    final fg = onField ? palette.field.ink : palette.colors.ink;
    return Tooltip(
      message: tooltip,
      child: Semantics(
        button: true,
        label: tooltip,
        child: Material(
          color: bg,
          shape: const CircleBorder(),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onPressed,
            customBorder: const CircleBorder(),
            child: SizedBox(
              width: size,
              height: size,
              child: Icon(icon, size: 20, color: fg),
            ),
          ),
        ),
      ),
    );
  }
}

/// Soft pill search input matching the Shift Devices and Explore mockups.
class ShiftPillSearchField extends StatelessWidget {
  const ShiftPillSearchField({
    super.key,
    required this.controller,
    required this.hintText,
    this.onChanged,
    this.onSubmitted,
    this.onClear,
  });

  final TextEditingController controller;
  final String hintText;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final VoidCallback? onClear;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: controller,
      builder: (context, value, _) {
        return Container(
          height: 48,
          decoration: BoxDecoration(
            color: palette.colors.subtle,
            borderRadius: BorderRadius.circular(999),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 14),
          child: Row(
            children: <Widget>[
              Icon(Icons.search_rounded, size: 20, color: palette.colors.muted),
              const SizedBox(width: 10),
              Expanded(
                child: TextField(
                  controller: controller,
                  onChanged: onChanged,
                  onSubmitted: onSubmitted,
                  textInputAction: TextInputAction.search,
                  style: ShiftTypography.body.toTextStyle(
                    color: palette.colors.ink,
                    platform: palette.platform,
                  ),
                  decoration: InputDecoration(
                    hintText: hintText,
                    hintStyle: ShiftTypography.body.toTextStyle(
                      color: palette.colors.muted,
                      platform: palette.platform,
                    ),
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    isDense: true,
                    contentPadding: EdgeInsets.zero,
                    filled: false,
                  ),
                ),
              ),
              if (value.text.isNotEmpty)
                IconButton(
                  tooltip: 'Clear search',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 32,
                    minHeight: 32,
                  ),
                  onPressed: () {
                    controller.clear();
                    onClear?.call();
                    onChanged?.call('');
                  },
                  icon: Icon(
                    Icons.close_rounded,
                    size: 18,
                    color: palette.colors.muted,
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

/// Option descriptor for [ShiftPillSegmentedControl].
class ShiftSegmentOption<T> {
  const ShiftSegmentOption({required this.value, required this.label});

  final T value;
  final String label;
}

/// Pill segmented control matching the Shift mockups (`Open 5 | Snoozed 1`,
/// `Type | Network | Vendor`): soft track with elevated white/segment active pill.
class ShiftPillSegmentedControl<T> extends StatelessWidget {
  const ShiftPillSegmentedControl({
    super.key,
    required this.options,
    required this.selected,
    required this.onChanged,
  });

  final List<ShiftSegmentOption<T>> options;
  final T selected;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: palette.colors.subtle,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        children: <Widget>[
          for (final option in options)
            Expanded(
              child: _SegmentPill<T>(
                option: option,
                active: option.value == selected,
                onTap: () => onChanged(option.value),
              ),
            ),
        ],
      ),
    );
  }
}

class _SegmentPill<T> extends StatelessWidget {
  const _SegmentPill({
    required this.option,
    required this.active,
    required this.onTap,
  });

  final ShiftSegmentOption<T> option;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final isLight = palette.brightness == Brightness.light;
    return Semantics(
      button: true,
      selected: active,
      label: option.label,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: AnimatedContainer(
          duration: MediaQuery.disableAnimationsOf(context)
              ? Duration.zero
              : const Duration(milliseconds: 160),
          curve: Curves.easeOut,
          constraints: const BoxConstraints(minHeight: 40),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: active ? palette.colors.segment : Colors.transparent,
            borderRadius: BorderRadius.circular(999),
            boxShadow: active && isLight
                ? <BoxShadow>[
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.08),
                      blurRadius: 6,
                      offset: const Offset(0, 2),
                    ),
                  ]
                : null,
          ),
          alignment: Alignment.center,
          child: Text(
            option.label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: ShiftTypography.label
                .toTextStyle(
                  color: active ? palette.colors.ink : palette.colors.muted,
                  platform: palette.platform,
                )
                .copyWith(
                  fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                ),
          ),
        ),
      ),
    );
  }
}

/// Tab descriptor for [ShiftFloatingTabBar].
class ShiftNavTabItem {
  const ShiftNavTabItem({
    required this.label,
    required this.icon,
    required this.selectedIcon,
    this.badgeText,
  });

  final String label;
  final IconData icon;
  final IconData selectedIcon;
  final String? badgeText;
}

/// Floating frosted pill bottom tab bar matching the approved Shift iOS mockups.
class ShiftFloatingTabBar extends StatelessWidget {
  const ShiftFloatingTabBar({
    super.key,
    required this.items,
    required this.selectedIndex,
    required this.onSelected,
  });

  final List<ShiftNavTabItem> items;
  final int selectedIndex;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final isLight = palette.brightness == Brightness.light;
    final bg = isLight
        ? palette.colors.surface.withValues(alpha: 0.92)
        : palette.colors.raised.withValues(alpha: 0.92);

    return SafeArea(
      top: false,
      minimum: const EdgeInsets.fromLTRB(16, 0, 16, 10),
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(999),
          boxShadow: <BoxShadow>[
            BoxShadow(
              color: Colors.black.withValues(alpha: isLight ? 0.14 : 0.42),
              blurRadius: 22,
              offset: const Offset(0, 8),
            ),
          ],
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(999),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
            child: Container(
              height: 66,
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: palette.colors.line, width: 0.75),
              ),
              child: Row(
                children: <Widget>[
                  for (var i = 0; i < items.length; i++)
                    Expanded(
                      child: _FloatingTabButton(
                        item: items[i],
                        selected: i == selectedIndex,
                        onTap: () => onSelected(i),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _FloatingTabButton extends StatelessWidget {
  const _FloatingTabButton({
    required this.item,
    required this.selected,
    required this.onTap,
  });

  final ShiftNavTabItem item;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final fg = selected ? palette.colors.brand : palette.colors.ink;
    final badge = item.badgeText;

    return Semantics(
      button: true,
      selected: selected,
      label: badge != null && badge.isNotEmpty
          ? '${item.label}, $badge'
          : item.label,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        child: Container(
          decoration: BoxDecoration(
            color: selected ? palette.colors.selected : Colors.transparent,
            borderRadius: BorderRadius.circular(999),
          ),
          alignment: Alignment.center,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Stack(
                clipBehavior: Clip.none,
                children: <Widget>[
                  Icon(
                    selected ? item.selectedIcon : item.icon,
                    size: 22,
                    color: fg,
                  ),
                  if (badge != null && badge.isNotEmpty)
                    Positioned(
                      right: -10,
                      top: -5,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 1.5,
                        ),
                        constraints: const BoxConstraints(minWidth: 18),
                        decoration: BoxDecoration(
                          color: palette.status.critical.fill,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        alignment: Alignment.center,
                        child: Text(
                          badge,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 10,
                            fontWeight: FontWeight.w700,
                            height: 1.1,
                            fontFeatures: <FontFeature>[
                              FontFeature.tabularFigures(),
                            ],
                          ),
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 2),
              Text(
                item.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  color: fg,
                  height: 1.15,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
