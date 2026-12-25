import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';

import '../../core/models/alert.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/shift_chrome.dart';
import '../../widgets/shift_rows.dart';
import '../../widgets/shift_states.dart';
import 'scale_alerts_widgets.dart';
import 'scale_shared.dart';

/// How long a staged batch action waits for Undo before it is committed.
const Duration scaleBatchUndoWindow = Duration(seconds: 5);

/// Grouping axis for the scaled Alerts overview.
enum ScaleAlertGroupBy {
  cause('Cause'),
  device('Device'),
  site('Site'),
  age('Age');

  const ScaleAlertGroupBy(this.label);
  final String label;
}

/// Scaled Alerts overview.
///
/// Key invariants:
/// - `emergency` and `critical` are counted together, sorted strictly
///   `emergency` above `critical`, and emergency rows read `"emergency"`.
/// - Open alerts include `acknowledged` (`pending`, `escalated`, `acknowledged`).
/// - Groups with `<= 20` alerts unfold inline via caret; `> 20` open a
///   sub-grouped page with scoped search via chevron.
/// - Supports batch actions with a 5-second undo bar.
class ScaleAlertsScreen extends StatefulWidget {
  const ScaleAlertsScreen({
    super.key,
    required this.alerts,
    this.now,
    this.deviceSites = const <String, String>{},
    this.deviceNames = const <String, String>{},
    this.initialGroupBy = ScaleAlertGroupBy.cause,
    this.serverName,
    this.serverSupportsActions = true,
    this.staleSince,
    this.offline = false,
    this.onAlertTap,
    this.onBatchAction,
  });

  final List<AlertRecord> alerts;
  final DateTime? now;
  final Map<String, String> deviceSites;
  final Map<String, String> deviceNames;
  final ScaleAlertGroupBy initialGroupBy;
  final String? serverName;
  final bool serverSupportsActions;
  final DateTime? staleSince;
  final bool offline;
  final ValueChanged<AlertRecord>? onAlertTap;
  final Future<AlertBatchOutcome?> Function(
    AlertActionType action,
    List<AlertRecord> selected,
  )?
  onBatchAction;

  @override
  State<ScaleAlertsScreen> createState() => _ScaleAlertsScreenState();
}

class _ScaleAlertsScreenState extends State<ScaleAlertsScreen> {
  final TextEditingController _searchController = TextEditingController();
  late ScaleAlertGroupBy _groupBy;
  final Set<String> _selectedIds = <String>{};
  String? _undoMessage;
  VoidCallback? _pendingCommit;
  Set<String> _pendingIds = <String>{};
  Timer? _commitTimer;
  final Set<String> _hiddenByPendingAction = <String>{};
  final Map<String, AlertRecord> _updated = <String, AlertRecord>{};
  bool _routeMissing = false;
  String? _serverName;
  String? _notice;
  bool _showUrgentOnly = false;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _groupBy = widget.initialGroupBy;
  }

  @override
  void dispose() {
    _commitTimer?.cancel();
    final pending = _pendingCommit;
    _pendingCommit = null;
    pending?.call();
    _searchController.dispose();
    super.dispose();
  }

  DateTime get _now => (widget.now ?? DateTime.now()).toUtc();

  bool get _actionsSupported => widget.serverSupportsActions && !_routeMissing;

  List<AlertRecord> get _alerts => [
    for (final alert in widget.alerts) _updated[alert.id] ?? alert,
  ];

  List<AlertRecord> get _openAlerts {
    final q = _query.trim().toLowerCase();
    final open = _alerts.where((a) {
      if (!a.isOpen || _hiddenByPendingAction.contains(a.id)) return false;
      if (_showUrgentOnly && !a.severity.isHighPriority) return false;
      if (q.isEmpty) return true;
      final hay =
          '${a.title} ${a.severity.wireName} ${_deviceKey(a)} ${_causeKey(a)} ${_siteKey(a)}'
              .toLowerCase();
      return hay.contains(q);
    }).toList()..sort(_compareAlerts);
    return open;
  }

  static int _compareAlerts(AlertRecord a, AlertRecord b) {
    final sev = a.severity.compareTo(b.severity);
    if (sev != 0) return sev;
    final ackA = a.status.isUnacknowledgedOpen ? 0 : 1;
    final ackB = b.status.isUnacknowledgedOpen ? 0 : 1;
    if (ackA != ackB) return ackA.compareTo(ackB);
    final timeA = a.triggeredAt ?? DateTime.fromMillisecondsSinceEpoch(0);
    final timeB = b.triggeredAt ?? DateTime.fromMillisecondsSinceEpoch(0);
    return timeB.compareTo(timeA);
  }

  String _causeKey(AlertRecord alert) {
    final source = alert.metricName?.trim();
    if (source != null && source.isNotEmpty) return source;
    final title = alert.title.trim();
    if (title.isNotEmpty) return title;
    return alert.sourceType?.trim().isNotEmpty == true
        ? alert.sourceType!.trim()
        : 'Other alert';
  }

  String _deviceKey(AlertRecord alert) {
    final uid = alert.deviceUid?.trim();
    if (uid == null || uid.isEmpty) return 'Not tied to a device';
    return widget.deviceNames[uid] ?? uid;
  }

  String _siteKey(AlertRecord alert) {
    final uid = alert.deviceUid?.trim();
    if (uid == null || uid.isEmpty) return 'Not tied to a device';
    final site =
        widget.deviceSites[uid] ??
        alert.tags.firstWhere((t) => t.startsWith('site:'), orElse: () => '');
    if (site.startsWith('site:')) return site.substring(5);
    return site.trim().isEmpty ? 'Unknown site' : site.trim();
  }

  String _ageKey(AlertRecord alert) {
    final triggered = alert.triggeredAt;
    if (triggered == null) return 'Unknown age';
    final age = _now.difference(triggered.toUtc());
    if (age < const Duration(hours: 1)) return 'Under 1 hour';
    if (age < const Duration(hours: 24)) return '1 to 24 hours';
    if (age < const Duration(days: 7)) return '1 to 7 days';
    return 'Over 7 days';
  }

  String _groupKeyFor(AlertRecord alert, ScaleAlertGroupBy axis) {
    return switch (axis) {
      ScaleAlertGroupBy.cause => _causeKey(alert),
      ScaleAlertGroupBy.device => _deviceKey(alert),
      ScaleAlertGroupBy.site => _siteKey(alert),
      ScaleAlertGroupBy.age => _ageKey(alert),
    };
  }

  String _secondaryKeyFor(AlertRecord alert) {
    return switch (_groupBy) {
      ScaleAlertGroupBy.cause => _deviceKey(alert),
      ScaleAlertGroupBy.device => _causeKey(alert),
      ScaleAlertGroupBy.site => _deviceKey(alert),
      ScaleAlertGroupBy.age => _causeKey(alert),
    };
  }

  String _secondaryAxisLabel() {
    return switch (_groupBy) {
      ScaleAlertGroupBy.cause => 'device',
      ScaleAlertGroupBy.device => 'cause',
      ScaleAlertGroupBy.site => 'device',
      ScaleAlertGroupBy.age => 'cause',
    };
  }

  AlertSeverity _worstSeverity(List<AlertRecord> list) {
    var best = AlertSeverity.unknown;
    for (final alert in list) {
      if (alert.severity.rank > best.rank) best = alert.severity;
    }
    return best;
  }

  void _toggleSelected(String id) {
    setState(() {
      if (!_selectedIds.remove(id)) _selectedIds.add(id);
    });
  }

  void _triggerBatchAction(AlertActionType action) {
    final targets = _openAlerts
        .where((a) => _selectedIds.contains(a.id))
        .toList();
    if (targets.isEmpty) return;

    final actionLabel = switch (action) {
      AlertActionType.acknowledge => 'Acknowledged',
      AlertActionType.snooze => 'Snoozed',
      AlertActionType.unsnooze => 'Unsnoozed',
      AlertActionType.resolve => 'Resolved',
    };
    final ids = targets.map((a) => a.id).toSet();

    _flushPendingCommit();
    setState(() {
      if (action == AlertActionType.resolve) {
        _hiddenByPendingAction.addAll(ids);
      }
      _selectedIds.clear();
      _undoMessage = '$actionLabel ${formatScaleCount(targets.length)} alerts';
      _pendingIds = ids;
      _pendingCommit = () => unawaited(_commit(action, targets));
    });
    _commitTimer = Timer(scaleBatchUndoWindow, _flushPendingCommit);
  }

  Future<void> _commit(
    AlertActionType action,
    List<AlertRecord> targets,
  ) async {
    final onBatchAction = widget.onBatchAction;
    if (onBatchAction == null) return;
    final outcome = await onBatchAction(action, targets);
    if (!mounted) return;
    setState(() {
      if (outcome == null) {
        _hiddenByPendingAction.removeAll(targets.map((a) => a.id));
        return;
      }
      _updated.addAll(outcome.applied);
      _hiddenByPendingAction
        ..removeAll(outcome.notApplied)
        ..addAll(outcome.removed);
      if (outcome.routeMissing) {
        _routeMissing = true;
        _serverName = outcome.serverName;
      }
      _notice = outcome.notice;
    });
  }

  void _flushPendingCommit() {
    _commitTimer?.cancel();
    _commitTimer = null;
    final pending = _pendingCommit;
    if (pending == null) return;
    setState(() {
      _pendingCommit = null;
      _pendingIds = <String>{};
      _undoMessage = null;
    });
    pending();
  }

  void _undoBatchAction() {
    _commitTimer?.cancel();
    _commitTimer = null;
    setState(() {
      _hiddenByPendingAction.removeAll(_pendingIds);
      _pendingIds = <String>{};
      _undoMessage = null;
      _pendingCommit = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final open = _openAlerts;
    final allOpenUnfiltered = _alerts
        .where((a) => a.isOpen && !_hiddenByPendingAction.contains(a.id))
        .toList();

    final emergencyCount = allOpenUnfiltered
        .where((a) => a.severity == AlertSeverity.emergency)
        .length;
    final criticalCount = allOpenUnfiltered
        .where((a) => a.severity == AlertSeverity.critical)
        .length;
    final urgentTotal = emergencyCount + criticalCount;
    final acknowledgedCount = allOpenUnfiltered
        .where((a) => a.status == AlertStatus.acknowledged)
        .length;
    final untiedCount = allOpenUnfiltered
        .where((a) => a.deviceUid == null || a.deviceUid!.trim().isEmpty)
        .length;
    final unknownSiteCount = allOpenUnfiltered
        .where(
          (a) =>
              a.deviceUid != null &&
              a.deviceUid!.trim().isNotEmpty &&
              _siteKey(a) == 'Unknown site',
        )
        .length;
    final urgentUnackCount = allOpenUnfiltered
        .where((a) => a.triggersHomeRed(_now))
        .length;

    final grouped = <String, List<AlertRecord>>{};
    for (final alert in open) {
      grouped.putIfAbsent(_groupKeyFor(alert, _groupBy), () => []).add(alert);
    }
    final sortedKeys = grouped.keys.toList()
      ..sort((a, b) {
        final sevCmp = _worstSeverity(grouped[a]!)
            .compareTo(_worstSeverity(grouped[b]!));
        if (sevCmp != 0) return sevCmp;
        final countCmp = grouped[b]!.length.compareTo(grouped[a]!.length);
        if (countCmp != 0) return countCmp;
        return a.compareTo(b);
      });
    final maxGroupCount = scaleMaxGroupCount(grouped.values);

    final urgentAlerts = open.where((a) => a.severity.isHighPriority).toList();

    final unknowns = <String>[
      if (unknownSiteCount > 0)
        '${formatScaleCount(unknownSiteCount)} open alerts lack a site tag',
      if (untiedCount > 0)
        '${formatScaleCount(untiedCount)} open alerts are not tied to a device',
    ];
    final headline = urgentTotal > 0
        ? '${formatScaleCount(urgentTotal)} emergency & critical alerts open'
        : '${formatScaleCount(allOpenUnfiltered.length)} open alerts';
    final detailParts = <String>[
      if (emergencyCount > 0) '${formatScaleCount(emergencyCount)} emergency',
      if (criticalCount > 0) '${formatScaleCount(criticalCount)} critical',
      '${formatScaleCount(allOpenUnfiltered.length)} open total',
      if (acknowledgedCount > 0)
        '${formatScaleCount(acknowledgedCount)} acknowledged',
    ];

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: Stack(
        children: <Widget>[
          Column(
            children: <Widget>[
              ScaleTopBar(
                searchController: _searchController,
                searchHint: 'Search alerts',
                onSearchChanged: (value) => setState(() => _query = value),
                trailing: <Widget>[
                  if (_selectedIds.isNotEmpty)
                    ShiftCircleButton(
                      icon: Icons.close_rounded,
                      tooltip: 'Clear selection',
                      onPressed: () => setState(_selectedIds.clear),
                    ),
                ],
              ),
              if (widget.offline || widget.staleSince != null)
                ShiftStaleBanner(
                  since: widget.staleSince,
                  offline: widget.offline,
                ),
              if (!_actionsSupported)
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    ShiftSpacing.side,
                    ShiftSpacing.small,
                    ShiftSpacing.side,
                    0,
                  ),
                  child: ShiftAlert404Banner(
                    name: _serverName ?? widget.serverName ?? 'This server',
                  ),
                ),
              if (_notice != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    ShiftSpacing.side,
                    ShiftSpacing.small,
                    ShiftSpacing.side,
                    0,
                  ),
                  child: Container(
                    key: const ValueKey<String>('scale_alerts_notice'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: ShiftSpacing.medium,
                      vertical: ShiftSpacing.small,
                    ),
                    decoration: BoxDecoration(
                      color: palette.colors.subtle,
                      borderRadius: BorderRadius.circular(ShiftRadii.control),
                    ),
                    child: Row(
                      children: <Widget>[
                        Expanded(
                          child: Text(
                            _notice!,
                            style: ShiftTypography.detail.toTextStyle(
                              color: palette.colors.ink,
                              platform: palette.platform,
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: 'Dismiss notice',
                          icon: const Icon(Icons.close_rounded, size: 18),
                          onPressed: () => setState(() => _notice = null),
                        ),
                      ],
                    ),
                  ),
                ),
              if (urgentUnackCount > 0 && !_showUrgentOnly)
                ScaleUrgentAlertBar(
                  count: urgentUnackCount,
                  onShow: () => setState(() => _showUrgentOnly = true),
                ),
              if (_showUrgentOnly)
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    ShiftSpacing.side,
                    ShiftSpacing.small,
                    ShiftSpacing.side,
                    0,
                  ),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          'Showing emergency & critical only',
                          style: ShiftTypography.label.toTextStyle(
                            color: palette.status.critical.foreground,
                            platform: palette.platform,
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: () =>
                            setState(() => _showUrgentOnly = false),
                        child: const Text('Show open'),
                      ),
                    ],
                  ),
                ),
              Expanded(
                child: allOpenUnfiltered.isEmpty
                    ? const ShiftEmptyView(
                        title: 'No open alerts',
                        message: 'Emergency, critical, warning, and acknowledged alerts appear here.',
                      )
                    : open.isEmpty && _query.trim().isNotEmpty
                    ? ScaleNoMatchesView(query: _query)
                    : ListView(
                        padding: EdgeInsets.only(
                          bottom:
                              _selectedIds.isNotEmpty || _undoMessage != null
                              ? 96
                              : ShiftSpacing.large,
                        ),
                        children: <Widget>[
                          ScaleHeadline(
                            headline: headline,
                            detail: detailParts.join(' · '),
                            unknownsNotes: unknowns,
                            accentColor: urgentTotal > 0
                                ? palette.status.critical.foreground
                                : null,
                          ),
                          if (urgentAlerts.isNotEmpty) ...<Widget>[
                            const ShiftSectionHeader(
                              title: 'Emergency & critical',
                            ),
                            ScaleSectionSurface(
                              children: <Widget>[
                                for (
                                  var i = 0;
                                  i < urgentAlerts.length && i < 12;
                                  i++
                                ) ...<Widget>[
                                  if (i > 0) const ShiftHairlineDivider(),
                                  _buildAlertRow(urgentAlerts[i]),
                                ],
                                if (urgentAlerts.length > 12) ...<Widget>[
                                  const ShiftHairlineDivider(),
                                  ExpandableScaleGroup<AlertRecord>(
                                    title: 'More emergency & critical',
                                    totalCount: urgentAlerts.length,
                                    members: urgentAlerts
                                        .map(_toMember)
                                        .toList(),
                                    memberBuilder: (ctx, item) =>
                                        _buildAlertRow(item),
                                    subGroupAxisLabel: 'device',
                                    subGroupKeyOf: _deviceKey,
                                    searchHint: 'Search urgent alerts',
                                  ),
                                ],
                              ],
                            ),
                          ],
                          const ShiftSectionHeader(title: 'Open alert groups'),
                          ScaleFilterBar<ScaleAlertGroupBy>(
                            options: ScaleAlertGroupBy.values,
                            selected: _groupBy,
                            labelOf: (axis) => axis.label,
                            onSelected: (axis) =>
                                setState(() => _groupBy = axis),
                          ),
                          ScaleSectionSurface(
                            children: <Widget>[
                              for (
                                var i = 0;
                                i < sortedKeys.length;
                                i++
                              ) ...<Widget>[
                                if (i > 0) const ShiftHairlineDivider(),
                                ExpandableScaleGroup<AlertRecord>(
                                  title: sortedKeys[i],
                                  subtitle: _worstSeverity(
                                    grouped[sortedKeys[i]]!,
                                  ).wireName,
                                  totalCount: grouped[sortedKeys[i]]!.length,
                                  fraction:
                                      grouped[sortedKeys[i]]!.length /
                                      maxGroupCount,
                                  barColor: alertSeverityColor(
                                    palette,
                                    _worstSeverity(grouped[sortedKeys[i]]!),
                                  ),
                                  members: grouped[sortedKeys[i]]!
                                      .map(_toMember)
                                      .toList(),
                                  memberBuilder: (ctx, item) =>
                                      _buildAlertRow(item),
                                  subGroupAxisLabel: _secondaryAxisLabel(),
                                  subGroupKeyOf: _secondaryKeyFor,
                                  searchHint:
                                      'Search alerts in ${sortedKeys[i]}',
                                ),
                              ],
                            ],
                          ),
                          const ShiftSectionHeader(title: 'Summary'),
                          ScaleSectionSurface(
                            children: <Widget>[
                              ScaleSummaryRow(
                                title: 'Acknowledged (included above)',
                                value: formatScaleCount(acknowledgedCount),
                              ),
                              if (untiedCount > 0) ...<Widget>[
                                const ShiftHairlineDivider(),
                                ScaleSummaryRow(
                                  title: 'Not tied to a device',
                                  value: formatScaleCount(untiedCount),
                                ),
                              ],
                            ],
                          ),
                        ],
                      ),
              ),
            ],
          ),
          if (_selectedIds.isNotEmpty)
            Positioned(
              left: ShiftSpacing.side,
              right: ShiftSpacing.side,
              bottom: ShiftSpacing.medium,
              child: ScaleAlertBatchBar(
                count: _selectedIds.length,
                enabled: _actionsSupported,
                onAcknowledge: () =>
                    _triggerBatchAction(AlertActionType.acknowledge),
                onSnooze: () => _triggerBatchAction(AlertActionType.snooze),
                onResolve: () => _triggerBatchAction(AlertActionType.resolve),
              ),
            ),
          if (_undoMessage != null)
            Positioned(
              left: ShiftSpacing.side,
              right: ShiftSpacing.side,
              bottom: ShiftSpacing.medium,
              child: ShiftUndoBar(
                key: ObjectKey(_pendingIds),
                message: _undoMessage!,
                onUndo: _undoBatchAction,
              ),
            ),
        ],
      ),
    );
  }

  ScaleGroupMember<AlertRecord> _toMember(AlertRecord alert) {
    return ScaleGroupMember<AlertRecord>(
      id: alert.id,
      item: alert,
      searchText:
          '${alert.title} ${alert.severity.wireName} ${_deviceKey(alert)} ${_causeKey(alert)} ${_siteKey(alert)}',
    );
  }

  Widget _buildAlertRow(AlertRecord alert) {
    final selected = _selectedIds.contains(alert.id);
    return ScaleAlertRow(
      alert: alert,
      deviceLabel: _deviceKey(alert),
      now: _now,
      selected: selected,
      onTap: () {
        if (_selectedIds.isNotEmpty) {
          _toggleSelected(alert.id);
        } else {
          widget.onAlertTap?.call(alert);
        }
      },
      onLongPress: () => _toggleSelected(alert.id),
      onToggleSelect: (_) => _toggleSelected(alert.id),
    );
  }
}
