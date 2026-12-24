import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/features/home/home_state_model.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';
import 'package:serviceradar_mobile/widgets/shift_rows.dart';
import 'package:serviceradar_mobile/widgets/shift_states.dart';

/// Alerts list screen:
/// - Displays open alerts **including acknowledged** (`pending`, `acknowledged`,
///   `escalated`), sorted `severity:desc` (`emergency` > `critical` > `warning`
///   > `info`).
/// - Segmented filter (`Open` / `Unacknowledged` / `Acknowledged` / `Snoozed`).
/// - Batch Acknowledge with 5-second [ShiftUndoBar].
/// - Single-shot [ShiftAlert404Banner] when server lacks alert action routes.
/// - Plain reload notice for deleted alerts and partial batch summaries.
class AlertsScreen extends ConsumerStatefulWidget {
  const AlertsScreen({super.key, this.onOpenAlert});

  final ValueChanged<AlertRecord>? onOpenAlert;

  @override
  ConsumerState<AlertsScreen> createState() => _AlertsScreenState();
}

class _AlertsScreenState extends ConsumerState<AlertsScreen> {
  bool _selecting = false;
  final Set<String> _selectedIds = <String>{};

  void _toggleSelectionMode() {
    setState(() {
      _selecting = !_selecting;
      _selectedIds.clear();
    });
  }

  void _toggleAlertSelection(String id) {
    setState(() {
      if (_selectedIds.contains(id)) {
        _selectedIds.remove(id);
      } else {
        _selectedIds.add(id);
      }
    });
  }

  void _stageSelectedAck() {
    if (_selectedIds.isEmpty) return;
    final ids = _selectedIds.toList(growable: false);
    ref.read(alertsControllerProvider.notifier).stageBatchAck(ids);
    setState(() {
      _selecting = false;
      _selectedIds.clear();
    });
  }

  String _severityWord(AlertSeverity severity) => switch (severity) {
    AlertSeverity.emergency => 'Emergency',
    AlertSeverity.critical => 'Critical',
    AlertSeverity.warning => 'Warning',
    AlertSeverity.info => 'Info',
    AlertSeverity.unknown => 'Unknown',
  };

  Color _severityColor(ShiftPalette palette, AlertSeverity severity) =>
      switch (severity) {
        AlertSeverity.emergency ||
        AlertSeverity.critical => palette.status.critical.foreground,
        AlertSeverity.warning => palette.status.warning.foreground,
        AlertSeverity.info => palette.colors.muted,
        AlertSeverity.unknown => palette.status.unknown.foreground,
      };

  String _statusWord(AlertRecord alert, DateTime now) {
    if (alert.isSnoozedAt(now)) return 'Snoozed';
    return switch (alert.status) {
      AlertStatus.pending => 'Open',
      AlertStatus.escalated => 'Escalated',
      AlertStatus.acknowledged => 'Acknowledged',
      AlertStatus.resolved => 'Resolved',
      AlertStatus.unknown => 'Open',
    };
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final now = ref.watch(clockProvider).now();
    final state = ref.watch(alertsControllerProvider);
    final filtered = state.filteredAt(now);
    final openCount = state.openAlertCount;
    final unackCount = state.unacknowledgedCountAt(now);

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      appBar: AppBar(
        title: Text(_selecting ? '${_selectedIds.length} selected' : 'Alerts'),
        actions: <Widget>[
          if (_selecting) ...<Widget>[
            TextButton(
              key: const ValueKey<String>('alerts_batch_ack_button'),
              onPressed: _selectedIds.isEmpty ? null : _stageSelectedAck,
              child: const Text('Acknowledge'),
            ),
            IconButton(
              tooltip: 'Cancel selection',
              onPressed: _toggleSelectionMode,
              icon: const Icon(Icons.close_rounded),
            ),
          ] else if (unackCount > 0)
            TextButton(
              key: const ValueKey<String>('alerts_select_mode_button'),
              onPressed: _toggleSelectionMode,
              child: const Text('Select'),
            ),
        ],
      ),
      body: Column(
        children: <Widget>[
          if (state.isOffline)
            ShiftStaleBanner(since: state.lastUpdatedAt, offline: true),
          if (state.routeMissingBannerVisible)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                ShiftSpacing.small,
                ShiftSpacing.side,
                0,
              ),
              child: ShiftAlert404Banner(name: state.serverName),
            ),
          if (state.notice != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                ShiftSpacing.small,
                ShiftSpacing.side,
                0,
              ),
              child: Container(
                key: const ValueKey<String>('alerts_notice_banner'),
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
                        state.notice!,
                        style: ShiftTypography.detail.toTextStyle(
                          color: palette.colors.ink,
                          platform: palette.platform,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: 'Dismiss notice',
                      icon: const Icon(Icons.close_rounded, size: 18),
                      onPressed: () => ref
                          .read(alertsControllerProvider.notifier)
                          .dismissNotice(),
                    ),
                  ],
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              ShiftSpacing.side,
              ShiftSpacing.medium,
              ShiftSpacing.side,
              ShiftSpacing.small,
            ),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: SegmentedButton<AlertFilter>(
                key: const ValueKey<String>('alerts_filter_segmented'),
                showSelectedIcon: false,
                segments: <ButtonSegment<AlertFilter>>[
                  ButtonSegment<AlertFilter>(
                    value: AlertFilter.open,
                    label: Text('Open ($openCount)'),
                  ),
                  ButtonSegment<AlertFilter>(
                    value: AlertFilter.unacknowledged,
                    label: Text('Unacknowledged ($unackCount)'),
                  ),
                  const ButtonSegment<AlertFilter>(
                    value: AlertFilter.acknowledged,
                    label: Text('Acknowledged'),
                  ),
                  const ButtonSegment<AlertFilter>(
                    value: AlertFilter.snoozed,
                    label: Text('Snoozed'),
                  ),
                ],
                selected: <AlertFilter>{state.filter},
                onSelectionChanged: (selection) {
                  if (selection.isEmpty) return;
                  ref
                      .read(alertsControllerProvider.notifier)
                      .setFilter(selection.first);
                },
              ),
            ),
          ),
          Expanded(
            child: state.isLoading && state.alerts.isEmpty
                ? ListView(
                    padding: const EdgeInsets.all(ShiftSpacing.side),
                    children: <Widget>[
                      ShiftSkeleton.block(height: 68),
                      const SizedBox(height: ShiftSpacing.small),
                      ShiftSkeleton.block(height: 68),
                      const SizedBox(height: ShiftSpacing.small),
                      ShiftSkeleton.block(height: 68),
                    ],
                  )
                : state.error != null && state.alerts.isEmpty
                ? ShiftErrorView(
                    message: state.error!,
                    onRetry: () =>
                        ref.read(alertsControllerProvider.notifier).refresh(),
                  )
                : filtered.isEmpty
                ? ShiftEmptyView(
                    icon: Icons.notifications_none_rounded,
                    title: switch (state.filter) {
                      AlertFilter.open => 'No open alerts',
                      AlertFilter.unacknowledged => 'No unacknowledged alerts',
                      AlertFilter.acknowledged => 'No acknowledged alerts',
                      AlertFilter.snoozed => 'No snoozed alerts',
                    },
                    message: 'Pull down to check for new alerts.',
                  )
                : RefreshIndicator(
                    onRefresh: () =>
                        ref.read(alertsControllerProvider.notifier).refresh(),
                    child: ListView.builder(
                      itemCount: filtered.length,
                      itemBuilder: (context, index) {
                        final alert = filtered[index];
                        final selected = _selectedIds.contains(alert.id);
                        final sevWord = _severityWord(alert.severity);
                        final statusWord = _statusWord(alert, now);
                        final timeWord = alert.triggeredAt != null
                            ? formatShortTime(alert.triggeredAt!)
                            : null;
                        final subtitleParts = <String>[
                          sevWord,
                          statusWord,
                          if (alert.deviceUid != null &&
                              alert.deviceUid!.isNotEmpty)
                            alert.deviceUid!,
                        ];
                        return Column(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            ShiftRow(
                              key: ValueKey<String>('alert_row_${alert.id}'),
                              title: alert.title,
                              subtitle: subtitleParts.join(' · '),
                              value: timeWord,
                              leading: _selecting
                                  ? Checkbox(
                                      value: selected,
                                      onChanged: (_) =>
                                          _toggleAlertSelection(alert.id),
                                    )
                                  : Icon(
                                      alert.severity.isHighPriority
                                          ? Icons.error_outline_rounded
                                          : Icons.warning_amber_rounded,
                                      color: _severityColor(
                                        palette,
                                        alert.severity,
                                      ),
                                    ),
                              trailing: _selecting
                                  ? ShiftTrailing.none
                                  : ShiftTrailing.chevron,
                              onTap: _selecting
                                  ? () => _toggleAlertSelection(alert.id)
                                  : () => widget.onOpenAlert?.call(alert),
                            ),
                            const ShiftHairlineDivider(),
                          ],
                        );
                      },
                    ),
                  ),
          ),
          if (state.pendingBatchAck != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                ShiftSpacing.small,
                ShiftSpacing.side,
                ShiftSpacing.medium,
              ),
              child: ShiftUndoBar(
                message: state.pendingBatchAck!.alertIds.length == 1
                    ? '1 alert acknowledged'
                    : '${state.pendingBatchAck!.alertIds.length} alerts acknowledged',
                onUndo: () =>
                    ref.read(alertsControllerProvider.notifier).undoBatchAck(),
                onCommit: () => ref
                    .read(alertsControllerProvider.notifier)
                    .commitBatchAck(),
              ),
            ),
        ],
      ),
    );
  }
}
