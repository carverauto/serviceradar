import 'package:material_ui/material_ui.dart';

import '../../theme/shift_theme.dart';
import '../../widgets/shift_rows.dart';
import 'scale_shared.dart';

/// Maximum number of members that unfold inline with a trailing caret.
/// Groups strictly larger than this navigate to a sub-grouped page with a
/// trailing chevron.
const int kScaleInlineExpandLimit = 20;

/// A member rendered inside an expanded group or sub-grouped drill-in page.
class ScaleGroupMember<T> {
  const ScaleGroupMember({
    required this.id,
    required this.item,
    required this.searchText,
  });

  final String id;
  final T item;
  final String searchText;
}

/// Shared expandable group enforcing the scale disclosure rule:
/// - `totalCount <= 20`: trailing caret unfolds members inline in place.
/// - `totalCount > 20`: trailing chevron `>` opens a sub-grouped page with
///   scoped search.
/// - `interactive == false`: NO trailing glyph.
class ExpandableScaleGroup<T> extends StatefulWidget {
  const ExpandableScaleGroup({
    super.key,
    required this.title,
    required this.totalCount,
    required this.members,
    required this.memberBuilder,
    this.subtitle,
    this.leading,
    this.countLabel,
    this.fraction,
    this.barColor,
    this.interactive = true,
    this.initiallyExpanded = false,
    this.subGroupAxisLabel = 'Group',
    this.subGroupKeyOf,
    this.onOpenDrillIn,
    this.inlineLimit = kScaleInlineExpandLimit,
    this.searchHint = 'Filter items',
  });

  final String title;
  final int totalCount;
  final List<ScaleGroupMember<T>> members;
  final Widget Function(BuildContext context, T item) memberBuilder;
  final String? subtitle;
  final Widget? leading;
  final String? countLabel;
  final double? fraction;
  final Color? barColor;
  final bool interactive;
  final bool initiallyExpanded;
  final String subGroupAxisLabel;
  final String Function(T item)? subGroupKeyOf;
  final VoidCallback? onOpenDrillIn;
  final int inlineLimit;
  final String searchHint;

  bool get drillsIn => totalCount > inlineLimit;

  @override
  State<ExpandableScaleGroup<T>> createState() =>
      _ExpandableScaleGroupState<T>();
}

class _ExpandableScaleGroupState<T> extends State<ExpandableScaleGroup<T>> {
  late bool _expanded;

  @override
  void initState() {
    super.initState();
    _expanded = widget.initiallyExpanded && !widget.drillsIn;
  }

  @override
  void didUpdateWidget(covariant ExpandableScaleGroup<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.drillsIn && _expanded) {
      _expanded = false;
    }
  }

  void _handleTap() {
    if (!widget.interactive) return;
    if (widget.drillsIn) {
      if (widget.onOpenDrillIn != null) {
        widget.onOpenDrillIn!();
        return;
      }
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => ScaleSubGroupPage<T>(
            title: widget.title,
            totalCount: widget.totalCount,
            members: widget.members,
            memberBuilder: widget.memberBuilder,
            subGroupAxisLabel: widget.subGroupAxisLabel,
            subGroupKeyOf: widget.subGroupKeyOf,
            searchHint: widget.searchHint,
            inlineLimit: widget.inlineLimit,
          ),
        ),
      );
      return;
    }
    setState(() => _expanded = !_expanded);
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final displayCount =
        widget.countLabel ?? formatScaleCount(widget.totalCount);
    final trailingIcon = !widget.interactive
        ? null
        : widget.drillsIn
        ? Icons.chevron_right_rounded
        : (_expanded ? Icons.expand_less_rounded : Icons.expand_more_rounded);

    final rowContent = ConstrainedBox(
      constraints: BoxConstraints(minHeight: widget.subtitle != null ? 62 : 52),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: ShiftSpacing.side,
          vertical: 10,
        ),
        child: Row(
          children: <Widget>[
            if (widget.leading != null) ...<Widget>[
              widget.leading!,
              const SizedBox(width: ShiftSpacing.small),
            ],
            Expanded(
              flex: 5,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    widget.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ShiftTypography.body.toTextStyle(
                      color: palette.colors.ink,
                      platform: palette.platform,
                    ),
                  ),
                  if (widget.subtitle != null &&
                      widget.subtitle!.trim().isNotEmpty) ...<Widget>[
                    const SizedBox(height: 2),
                    Text(
                      widget.subtitle!,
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
            if (widget.fraction != null) ...<Widget>[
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
                          widthFactor: widget.fraction!.clamp(0.0, 1.0),
                          child: ColoredBox(
                            color: widget.barColor ?? palette.colors.brandFill,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
            const SizedBox(width: ShiftSpacing.small),
            Text(
              displayCount,
              style: ShiftTypography.narrow.rowFigure.toTextStyle(
                color: palette.colors.ink,
                platform: palette.platform,
              ),
            ),
            if (trailingIcon != null) ...<Widget>[
              const SizedBox(width: ShiftSpacing.xsmall),
              Icon(trailingIcon, size: 20, color: palette.colors.muted),
            ],
          ],
        ),
      ),
    );

    final header = widget.interactive
        ? InkWell(
            onTap: _handleTap,
            splashColor: palette.colors.selected,
            highlightColor: palette.colors.selected,
            child: rowContent,
          )
        : rowContent;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        header,
        if (_expanded && !widget.drillsIn)
          ColoredBox(
            color: palette.colors.canvas,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                for (var i = 0; i < widget.members.length; i++) ...<Widget>[
                  const ShiftHairlineDivider(indent: ShiftSpacing.large),
                  Padding(
                    padding: const EdgeInsets.only(left: ShiftSpacing.small),
                    child: widget.memberBuilder(
                      context,
                      widget.members[i].item,
                    ),
                  ),
                ],
              ],
            ),
          ),
      ],
    );
  }
}

/// Drill-in sub-grouped page opened for groups with more than
/// [kScaleInlineExpandLimit] members. Includes scoped search.
class ScaleSubGroupPage<T> extends StatefulWidget {
  const ScaleSubGroupPage({
    super.key,
    required this.title,
    required this.totalCount,
    required this.members,
    required this.memberBuilder,
    this.subGroupAxisLabel = 'Group',
    this.subGroupKeyOf,
    this.searchHint = 'Filter items',
    this.inlineLimit = kScaleInlineExpandLimit,
  });

  final String title;
  final int totalCount;
  final List<ScaleGroupMember<T>> members;
  final Widget Function(BuildContext context, T item) memberBuilder;
  final String subGroupAxisLabel;
  final String Function(T item)? subGroupKeyOf;
  final String searchHint;
  final int inlineLimit;

  @override
  State<ScaleSubGroupPage<T>> createState() => _ScaleSubGroupPageState<T>();
}

class _ScaleSubGroupPageState<T> extends State<ScaleSubGroupPage<T>> {
  final TextEditingController _searchController = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final normalized = _query.trim().toLowerCase();
    final filtered = normalized.isEmpty
        ? widget.members
        : widget.members
              .where((m) => m.searchText.toLowerCase().contains(normalized))
              .toList();

    final grouped = <String, List<ScaleGroupMember<T>>>{};
    final keyFn = widget.subGroupKeyOf;
    if (keyFn != null) {
      for (final member in filtered) {
        final key = keyFn(member.item).trim();
        final bucket = key.isEmpty ? 'Other' : key;
        grouped.putIfAbsent(bucket, () => <ScaleGroupMember<T>>[]).add(member);
      }
    }
    final sortedKeys = grouped.keys.toList()
      ..sort((a, b) => grouped[b]!.length.compareTo(grouped[a]!.length));

    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      body: Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(
              ShiftSpacing.side,
              ShiftSpacing.small,
              ShiftSpacing.side,
              ShiftSpacing.small,
            ),
            child: TextField(
              key: const ValueKey<String>('scale_subgroup_search'),
              controller: _searchController,
              onChanged: (value) => setState(() => _query = value),
              decoration: InputDecoration(
                prefixIcon: const Icon(Icons.search_rounded, size: 20),
                hintText: widget.searchHint,
                isDense: true,
                filled: true,
                fillColor: palette.colors.surface,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(ShiftRadii.control),
                  borderSide: BorderSide(color: palette.colors.line),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(ShiftRadii.control),
                  borderSide: BorderSide(color: palette.colors.line),
                ),
              ),
            ),
          ),
          ScaleHeadline(
            headline: normalized.isEmpty
                ? '${formatScaleCount(widget.totalCount)} in ${widget.title}'
                : '${formatScaleCount(filtered.length)} matching "${_query.trim()}"',
            unknownsNotes: widget.members.length < widget.totalCount
                ? <String>[
                    'Showing ${formatScaleCount(widget.members.length)} loaded items of ${formatScaleCount(widget.totalCount)} total',
                  ]
                : const <String>[],
            padding: const EdgeInsets.fromLTRB(
              ShiftSpacing.side,
              0,
              ShiftSpacing.side,
              ShiftSpacing.small,
            ),
          ),
          Expanded(
            child: filtered.isEmpty
                ? Center(
                    child: Text(
                      'No matching items',
                      style: ShiftTypography.detail.toTextStyle(
                        color: palette.colors.muted,
                        platform: palette.platform,
                      ),
                    ),
                  )
                : ListView(
                    children: keyFn != null && sortedKeys.length > 1
                        ? <Widget>[
                            ShiftSectionHeader(
                              title: 'By ${widget.subGroupAxisLabel}',
                            ),
                            for (final key in sortedKeys) ...<Widget>[
                              const ShiftHairlineDivider(indent: 0),
                              ColoredBox(
                                color: palette.colors.surface,
                                child: ExpandableScaleGroup<T>(
                                  title: key,
                                  totalCount: grouped[key]!.length,
                                  members: grouped[key]!,
                                  memberBuilder: widget.memberBuilder,
                                  inlineLimit: widget.inlineLimit,
                                  searchHint: widget.searchHint,
                                ),
                              ),
                            ],
                          ]
                        : <Widget>[
                            for (final member in filtered) ...<Widget>[
                              const ShiftHairlineDivider(indent: 0),
                              ColoredBox(
                                color: palette.colors.surface,
                                child: widget.memberBuilder(
                                  context,
                                  member.item,
                                ),
                              ),
                            ],
                          ],
                  ),
          ),
        ],
      ),
    );
  }
}
