part of 'dashboards_screen.dart';

class _BreadcrumbBar extends StatelessWidget {
  const _BreadcrumbBar({
    required this.breadcrumbs,
    required this.onSelectFolder,
  });

  final List<FolderBreadcrumb> breadcrumbs;
  final ValueChanged<String?> onSelectFolder;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return SizedBox(
      height: 40,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
        children: <Widget>[
          TextButton(
            onPressed: () => onSelectFolder(null),
            child: const Text('All'),
          ),
          for (final crumb in breadcrumbs) ...<Widget>[
            Icon(
              Icons.chevron_right_rounded,
              size: 16,
              color: palette.colors.muted,
            ),
            TextButton(
              onPressed: () => onSelectFolder(crumb.id),
              child: Text(crumb.title),
            ),
          ],
        ],
      ),
    );
  }
}

class _DashboardRow extends StatelessWidget {
  const _DashboardRow({
    required this.baseUri,
    required this.auth,
    required this.item,
    required this.onTap,
    required this.onToggleFavorite,
  });

  final Uri baseUri;
  final ApiAuth auth;
  final DashboardSummary item;
  final VoidCallback onTap;
  final VoidCallback onToggleFavorite;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final subtitleParts = <String>[
      if (item.type == 'package') 'Package',
      if (item.description != null && item.description!.trim().isNotEmpty)
        item.description!.trim(),
    ];

    final webOnly = item.type == 'package' && !item.native;
    final row = Row(
      children: <Widget>[
        Expanded(
          child: ShiftRow(
            title: item.title,
            subtitle: subtitleParts.isEmpty ? null : subtitleParts.join(' · '),
            leading: Icon(
              item.type == 'package'
                  ? Icons.extension_outlined
                  : Icons.dashboard_outlined,
              color: palette.colors.muted,
            ),
            trailing: webOnly ? ShiftTrailing.none : ShiftTrailing.chevron,
            onTap: webOnly ? null : onTap,
          ),
        ),
        IconButton(
          tooltip: item.favorite ? 'Remove favorite' : 'Add favorite',
          onPressed: onToggleFavorite,
          icon: Icon(
            item.favorite ? Icons.star_rounded : Icons.star_outline_rounded,
            color: item.favorite ? palette.colors.brand : palette.colors.muted,
          ),
        ),
      ],
    );
    if (!webOnly) return row;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        row,
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
          child: DashboardWebActions(
            baseUri: baseUri,
            auth: auth,
            kind: item.type,
            id: item.id,
            path: item.webPath,
          ),
        ),
      ],
    );
  }
}
