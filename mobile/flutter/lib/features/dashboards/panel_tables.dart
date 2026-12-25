import 'package:material_ui/material_ui.dart';

import '../../core/models/panel_data.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/shift_rows.dart';

/// Returns `null` when a cell is missing or a lone placeholder dash (`-`/`—`).
String? cleanDisplayCell(String? raw) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed == '-' || trimmed == '—') {
    return null;
  }
  return trimmed;
}

/// Formats a numeric value cleanly with compact trailing zeros removed.
String formatPanelNumber(num value) {
  if (value is int) return '$value';
  if (!value.isFinite) return '';
  if (value.abs() < 1e15 && value == value.roundToDouble()) {
    return '${value.toInt()}';
  }
  final fixed = value.toStringAsFixed(2);
  if (fixed.contains('e')) return value.toString();
  return fixed.replaceFirst(RegExp(r'\.?0+$'), '');
}

/// Resolves a panel severity wire string to a Shift status token.
ShiftStatusToken statusTokenForSeverity(
  ShiftPalette palette,
  String? severity,
) {
  return switch (severity?.toLowerCase()) {
    'ok' || 'healthy' || 'normal' || 'up' => palette.status.ok,
    'warning' || 'warn' || 'degraded' || 'medium' => palette.status.warning,
    'critical' || 'error' || 'down' || 'high' => palette.status.critical,
    _ => palette.status.unknown,
  };
}

/// Shared truncation notice rendered beneath truncated panels.
class PanelTruncationNotice extends StatelessWidget {
  const PanelTruncationNotice({super.key, required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: ShiftSpacing.small),
      child: Row(
        children: <Widget>[
          Icon(
            Icons.info_outline_rounded,
            size: 16,
            color: palette.colors.muted,
          ),
          const SizedBox(width: ShiftSpacing.xsmall),
          Expanded(
            child: Text(
              message,
              style: ShiftTypography.caption.toTextStyle(
                color: palette.colors.muted,
                platform: palette.platform,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Renders a `status_list` panel with semantic status indicators and details.
class StatusListPanelView extends StatelessWidget {
  const StatusListPanelView({super.key, required this.data});

  final StatusListPanelData data;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    if (data.items.isEmpty) {
      return Text(
        'No items to display.',
        style: ShiftTypography.detail.toTextStyle(
          color: palette.colors.muted,
          platform: palette.platform,
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (var i = 0; i < data.items.length; i++) ...<Widget>[
          if (i > 0) const ShiftHairlineDivider(indent: 0),
          _StatusListRow(item: data.items[i]),
        ],
        if (data.truncated)
          const PanelTruncationNotice(
            message: 'Showing the first items only. Open on web for all rows.',
          ),
      ],
    );
  }
}

class _StatusListRow extends StatelessWidget {
  const _StatusListRow({required this.item});

  final StatusListItem item;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final token = statusTokenForSeverity(palette, item.status);
    final badgeText = cleanDisplayCell(item.statusText) ?? token.word;
    final detailText = cleanDisplayCell(item.detail);

    return Semantics(
      label: detailText == null
          ? '${item.label}, $badgeText'
          : '${item.label}, $badgeText, $detailText',
      child: ExcludeSemantics(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: Row(
            children: <Widget>[
              Container(
                width: 10,
                height: 10,
                decoration: BoxDecoration(
                  color: token.fill,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: ShiftSpacing.small),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      item.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ShiftTypography.body.toTextStyle(
                        color: palette.colors.ink,
                        platform: palette.platform,
                      ),
                    ),
                    if (detailText != null) ...<Widget>[
                      const SizedBox(height: 2),
                      Text(
                        detailText,
                        maxLines: 2,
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
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 4,
                ),
                decoration: BoxDecoration(
                  color: token.background,
                  borderRadius: BorderRadius.circular(ShiftRadii.control),
                ),
                child: Text(
                  badgeText,
                  style: ShiftTypography.caption.toTextStyle(
                    color: token.foreground,
                    platform: palette.platform,
                    weightOverride: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Formats a numeric value with thousands separators for table/KPI display
/// while preserving scientific notation and trailing-zero stripping.
String formatTableNumber(num value) {
  final raw = formatPanelNumber(value);
  if (!value.isFinite || value.abs() < 1000 || value.abs() >= 1e15) return raw;
  if (raw.contains('e') || raw.contains('E')) return raw;
  final parts = raw.split('.');
  final intPart = parts[0].replaceAllMapped(
    RegExp(r'(\d)(?=(\d{3})+$)'),
    (m) => '${m[1]},',
  );
  return parts.length > 1 ? '$intPart.${parts[1]}' : intPart;
}

/// Renders a typed `table` panel with tabular numerals, semantic cell pills,
/// unit formatting, and a tappable detail bottom sheet per row.
class TablePanelView extends StatelessWidget {
  const TablePanelView({super.key, required this.data, this.onFeatureLink});

  final TablePanelData data;
  final void Function(String linkType, String linkId)? onFeatureLink;

  String _formatCell(Object? raw, TableColumnDef col) {
    if (raw == null) return '';
    final unit = cleanDisplayCell(col.unit);
    return switch (col.type.toLowerCase()) {
      'boolean' => raw == true ? 'Yes' : (raw == false ? 'No' : ''),
      'number' || 'integer' || 'float' => _formatNumericWithUnit(raw, unit),
      'datetime' || 'timestamp' => _formatTimestamp('$raw'),
      _ => cleanDisplayCell('$raw') ?? '',
    };
  }

  static String _formatNumericWithUnit(Object raw, String? unit) {
    final text = raw is num
        ? formatTableNumber(raw)
        : (cleanDisplayCell('$raw') ?? '');
    if (text.isEmpty || unit == null) return text;
    return '$text $unit';
  }

  static String _formatTimestamp(String raw) {
    final cleaned = cleanDisplayCell(raw);
    if (cleaned == null) return '';
    final parsed = DateTime.tryParse(cleaned);
    if (parsed == null) return cleaned;
    final local = parsed.toLocal();
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    return '${local.year}-${local.month.toString().padLeft(2, '0')}-${local.day.toString().padLeft(2, '0')} $hh:$mm';
  }

  bool _isNumericColumn(String type) {
    final lower = type.toLowerCase();
    return lower == 'number' || lower == 'integer' || lower == 'float';
  }

  String? _severityFor(int rowIndex, int colIndex) {
    if (rowIndex >= data.rowSeverities.length) return null;
    final sevRow = data.rowSeverities[rowIndex];
    if (colIndex >= sevRow.length) return null;
    return cleanDisplayCell(sevRow[colIndex]);
  }

  void _openRowDetail(BuildContext context, int rowIndex) {
    final row = data.rows[rowIndex];
    final explicit = rowIndex < data.rowDetails.length
        ? data.rowDetails[rowIndex]
        : null;
    final fallbackTitle = () {
      for (var c = 0; c < data.columns.length; c++) {
        final text = _formatCell(
          c < row.length ? row[c] : null,
          data.columns[c],
        );
        if (text.isNotEmpty) return text;
      }
      return 'Row details';
    }();
    final title = explicit != null && cleanDisplayCell(explicit.title) != null
        ? explicit.title.trim()
        : fallbackTitle;
    final fields = explicit != null
        ? explicit.fields
        : <TableRowDetailField>[
            for (var c = 0; c < data.columns.length; c++)
              TableRowDetailField(
                label: data.columns[c].label,
                value: _formatCell(
                  c < row.length ? row[c] : null,
                  data.columns[c],
                ),
              ),
          ];
    final link = explicit?.link;

    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheetContext) => _TableRowDetailSheet(
        title: title,
        fields: fields,
        link: link,
        onFeatureLink: onFeatureLink,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    if (data.columns.isEmpty || data.rows.isEmpty) {
      return Text(
        'No rows to display.',
        style: ShiftTypography.detail.toTextStyle(
          color: palette.colors.muted,
          platform: palette.platform,
        ),
      );
    }

    final headerStyle = ShiftTypography.caption.toTextStyle(
      color: palette.colors.muted,
      platform: palette.platform,
      weightOverride: FontWeight.w600,
    );
    final cellStyle = ShiftTypography.detail.toTextStyle(
      color: palette.colors.ink,
      platform: palette.platform,
      tabularFigures: true,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: DataTable(
            showCheckboxColumn: false,
            headingRowHeight: 38,
            dataRowMinHeight: 40,
            dataRowMaxHeight: 56,
            horizontalMargin: 0,
            columnSpacing: ShiftSpacing.medium,
            dividerThickness: 1,
            columns: <DataColumn>[
              for (final col in data.columns)
                DataColumn(
                  numeric: _isNumericColumn(col.type),
                  label: Text(col.label, style: headerStyle),
                ),
            ],
            rows: <DataRow>[
              for (var r = 0; r < data.rows.length; r++)
                DataRow(
                  onSelectChanged: (_) => _openRowDetail(context, r),
                  cells: <DataCell>[
                    for (var c = 0; c < data.columns.length; c++)
                      DataCell(
                        _TableCellContent(
                          text: _formatCell(
                            c < data.rows[r].length ? data.rows[r][c] : null,
                            data.columns[c],
                          ),
                          severity: _severityFor(r, c),
                          baseStyle: cellStyle,
                        ),
                      ),
                  ],
                ),
            ],
          ),
        ),
        if (data.truncated)
          const PanelTruncationNotice(
            message: 'Results were truncated. Narrow the range or open on web.',
          ),
      ],
    );
  }
}

class _TableCellContent extends StatelessWidget {
  const _TableCellContent({
    required this.text,
    required this.severity,
    required this.baseStyle,
  });

  final String text;
  final String? severity;
  final TextStyle baseStyle;

  @override
  Widget build(BuildContext context) {
    if (severity == null || text.isEmpty) {
      return Text(text, style: baseStyle);
    }
    final palette = ShiftPalette.of(context);
    final token = statusTokenForSeverity(palette, severity);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: token.background,
        borderRadius: BorderRadius.circular(ShiftRadii.control),
      ),
      child: Text(
        text,
        style: baseStyle.copyWith(
          color: token.foreground,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

class _TableRowDetailSheet extends StatelessWidget {
  const _TableRowDetailSheet({
    required this.title,
    required this.fields,
    this.link,
    this.onFeatureLink,
  });

  final String title;
  final List<TableRowDetailField> fields;
  final TableRowDetailLink? link;
  final void Function(String linkType, String linkId)? onFeatureLink;

  String _linkActionLabel(String type) => switch (type.toLowerCase()) {
    'device' => 'Open device',
    'alert' => 'Open alert',
    'dashboard' => 'Open dashboard',
    _ => 'Open details',
  };

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final activeLink = link;
    final showAction =
        onFeatureLink != null &&
        activeLink != null &&
        activeLink.type.trim().isNotEmpty &&
        activeLink.id.trim().isNotEmpty;

    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.72,
        ),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(
            ShiftSpacing.side,
            ShiftSpacing.xsmall,
            ShiftSpacing.side,
            ShiftSpacing.large,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Semantics(
                header: true,
                child: Text(
                  title,
                  style: ShiftTypography.narrow.sheetTitle.toTextStyle(
                    color: palette.colors.ink,
                    platform: palette.platform,
                  ),
                ),
              ),
              const SizedBox(height: ShiftSpacing.medium),
              for (var i = 0; i < fields.length; i++) ...<Widget>[
                if (i > 0) const ShiftHairlineDivider(indent: 0),
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Expanded(
                        flex: 4,
                        child: Text(
                          fields[i].label,
                          style: ShiftTypography.detail.toTextStyle(
                            color: palette.colors.muted,
                            platform: palette.platform,
                          ),
                        ),
                      ),
                      const SizedBox(width: ShiftSpacing.medium),
                      Expanded(
                        flex: 6,
                        child: Text(
                          fields[i].value,
                          textAlign: TextAlign.right,
                          style: ShiftTypography.detail.toTextStyle(
                            color: palette.colors.ink,
                            platform: palette.platform,
                            tabularFigures: true,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              if (showAction) ...<Widget>[
                const SizedBox(height: ShiftSpacing.medium),
                FilledButton(
                  onPressed: () {
                    Navigator.of(context).pop();
                    onFeatureLink!(activeLink.type, activeLink.id);
                  },
                  child: Text(_linkActionLabel(activeLink.type)),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Renders a `pivot` matrix with tabular figures and empty missing cells.
class PivotPanelView extends StatelessWidget {
  const PivotPanelView({super.key, required this.data});

  final PivotPanelData data;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    if (data.columns.isEmpty || data.rows.isEmpty) {
      return Text(
        'No pivot values to display.',
        style: ShiftTypography.detail.toTextStyle(
          color: palette.colors.muted,
          platform: palette.platform,
        ),
      );
    }

    final headerStyle = ShiftTypography.caption.toTextStyle(
      color: palette.colors.muted,
      platform: palette.platform,
      weightOverride: FontWeight.w600,
    );
    final labelStyle = ShiftTypography.detail.toTextStyle(
      color: palette.colors.ink,
      platform: palette.platform,
      weightOverride: FontWeight.w600,
    );
    final valueStyle = ShiftTypography.detail.toTextStyle(
      color: palette.colors.ink,
      platform: palette.platform,
      tabularFigures: true,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: DataTable(
            headingRowHeight: 38,
            dataRowMinHeight: 40,
            dataRowMaxHeight: 48,
            horizontalMargin: 0,
            columnSpacing: ShiftSpacing.large,
            dividerThickness: 1,
            columns: <DataColumn>[
              DataColumn(label: Text(data.rowLabel, style: headerStyle)),
              for (final col in data.columns)
                DataColumn(numeric: true, label: Text(col, style: headerStyle)),
            ],
            rows: <DataRow>[
              for (final row in data.rows)
                DataRow(
                  cells: <DataCell>[
                    DataCell(Text(row.label, style: labelStyle)),
                    for (var c = 0; c < data.columns.length; c++)
                      DataCell(
                        Text(
                          c < row.cells.length && row.cells[c] != null
                              ? formatPanelNumber(row.cells[c]!)
                              : '',
                          style: valueStyle,
                        ),
                      ),
                  ],
                ),
            ],
          ),
        ),
        if (data.truncated)
          const PanelTruncationNotice(
            message: 'Pivot matrix was truncated. Narrow filters for all rows.',
          ),
      ],
    );
  }
}
