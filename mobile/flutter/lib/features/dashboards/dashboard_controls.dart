part of 'dashboard_detail_screen.dart';

class _HeaderToggleCircleButton extends StatelessWidget {
  const _HeaderToggleCircleButton({
    required this.icon,
    required this.tooltip,
    required this.active,
    required this.onPressed,
  });

  final IconData icon;
  final String tooltip;
  final bool active;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    if (!active) {
      return ShiftCircleButton(
        icon: icon,
        tooltip: tooltip,
        onPressed: onPressed,
      );
    }
    final palette = ShiftPalette.of(context);
    return Tooltip(
      message: tooltip,
      child: Semantics(
        button: true,
        selected: true,
        label: tooltip,
        child: Material(
          color: palette.colors.selected,
          shape: const CircleBorder(),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onPressed,
            customBorder: const CircleBorder(),
            child: SizedBox(
              width: 44,
              height: 44,
              child: Icon(icon, size: 20, color: palette.colors.brand),
            ),
          ),
        ),
      ),
    );
  }
}

class _ShiftPillButton extends StatelessWidget {
  const _ShiftPillButton({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final bg = selected ? palette.colors.brandFill : palette.colors.subtle;
    final fg = selected ? palette.colors.onBrand : palette.colors.ink;
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      child: Material(
        color: bg,
        shape: const StadiumBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          customBorder: const StadiumBorder(),
          child: Container(
            constraints: const BoxConstraints(minHeight: 36),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            alignment: Alignment.center,
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: ShiftTypography.label
                  .toTextStyle(color: fg, platform: palette.platform)
                  .copyWith(
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SectionTabStrip extends StatelessWidget {
  const _SectionTabStrip({
    required this.sections,
    required this.selected,
    required this.onSelected,
  });

  final List<String> sections;
  final String selected;
  final ValueChanged<String> onSelected;

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      key: const ValueKey<String>('dashboard_section_tabs'),
      scrollDirection: Axis.horizontal,
      child: Row(
        children: <Widget>[
          for (var i = 0; i < sections.length; i++) ...<Widget>[
            if (i > 0) const SizedBox(width: ShiftSpacing.small),
            _ShiftPillButton(
              label: sections[i],
              selected: selected == sections[i],
              onTap: () => onSelected(sections[i]),
            ),
          ],
        ],
      ),
    );
  }
}

class _TimeRangeStrip extends StatelessWidget {
  const _TimeRangeStrip({required this.selected, required this.onSelected});

  final DashboardTimeRange selected;
  final ValueChanged<DashboardTimeRange> onSelected;

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: <Widget>[
          for (
            var i = 0;
            i < DashboardTimeRange.values.length;
            i++
          ) ...<Widget>[
            if (i > 0) const SizedBox(width: ShiftSpacing.small),
            _ShiftPillButton(
              label: DashboardTimeRange.values[i].label,
              selected: selected == DashboardTimeRange.values[i],
              onTap: () => onSelected(DashboardTimeRange.values[i]),
            ),
          ],
        ],
      ),
    );
  }
}

class _DashboardPanelSection extends StatelessWidget {
  const _DashboardPanelSection({
    required this.panel,
    required this.state,
    required this.onRetry,
    this.adminBasemap,
    this.onFeatureLink,
    this.headlessMap = false,
  });

  final DashboardPanelDef panel;
  final _PanelLoadState state;
  final Map<String, Object?>? adminBasemap;
  final VoidCallback onRetry;
  final MapFeatureLinkHandler? onFeatureLink;
  final bool headlessMap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        ShiftSpacing.side,
        ShiftSpacing.medium,
        ShiftSpacing.side,
        ShiftSpacing.medium,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Semantics(
            header: true,
            child: Text(
              panel.title,
              style: ShiftTypography.narrow.section.toTextStyle(
                color: palette.colors.ink,
                platform: palette.platform,
              ),
            ),
          ),
          const SizedBox(height: ShiftSpacing.small),
          if (state.loading && state.envelope == null)
            ShiftSkeleton.block(height: 88)
          else if (state.errorMessage != null)
            PanelErrorView(
              error: PanelError(
                code: 'query_failed',
                message: state.errorMessage!,
              ),
              onRetry: onRetry,
            )
          else if (state.envelope != null)
            PanelRenderer(
              envelope: state.envelope!,
              mapPayloads: state.mapPayloads,
              adminBasemap: adminBasemap,
              onRetry: onRetry,
              onFeatureLink: onFeatureLink,
              headlessMap: headlessMap,
            )
          else
            ShiftSkeleton.block(height: 64),
        ],
      ),
    );
  }
}

class _VariableTextDialog extends StatefulWidget {
  const _VariableTextDialog({required this.label, required this.initialValue});

  final String label;
  final String initialValue;

  @override
  State<_VariableTextDialog> createState() => _VariableTextDialogState();
}

class _VariableTextDialogState extends State<_VariableTextDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialValue,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.label),
      content: TextField(
        controller: _controller,
        autofocus: true,
        decoration: InputDecoration(labelText: widget.label),
        onSubmitted: (value) => Navigator.of(context).pop(value),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_controller.text.trim()),
          child: const Text('Apply'),
        ),
      ],
    );
  }
}
