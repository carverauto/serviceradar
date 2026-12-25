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

/// Renders a typed `table` panel with tabular numerals and blank empty cells.
class TablePanelView extends StatelessWidget {
  const TablePanelView({super.key, required this.data});

  final TablePanelData data;

  String _formatCell(Object? raw, String type) {
    if (raw == null) return '';
    return switch (type.toLowerCase()) {
      'boolean' => raw == true ? 'Yes' : (raw == false ? 'No' : ''),
      'number' || 'integer' || 'float' =>
        raw is num ? formatPanelNumber(raw) : (cleanDisplayCell('$raw') ?? ''),
      'datetime' || 'timestamp' => _formatTimestamp('$raw'),
      _ => cleanDisplayCell('$raw') ?? '',
    };
  }

  static String _formatTimestamp(String raw) {
    final cleaned = cleanDisplayCell(raw);
    if (cleaned == null) return '';
    final parsed = DateTime.tryParse(cleaned);
    if (parsed == null) return cleaned;
    final utc = parsed.toLocal();
    final hh = utc.hour.toString().padLeft(2, '0');
    final mm = utc.minute.toString().padLeft(2, '0');
    return '${utc.year}-${utc.month.toString().padLeft(2, '0')}-${utc.day.toString().padLeft(2, '0')} $hh:$mm';
  }

  bool _isNumericColumn(String type) {
    final lower = type.toLowerCase();
    return lower == 'number' || lower == 'integer' || lower == 'float';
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
              for (final row in data.rows)
                DataRow(
                  cells: <DataCell>[
                    for (var c = 0; c < data.columns.length; c++)
                      DataCell(
                        Text(
                          _formatCell(
                            c < row.length ? row[c] : null,
                            data.columns[c].type,
                          ),
                          style: cellStyle,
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
