import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/features/home/home_state_model.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';
import 'package:serviceradar_mobile/widgets/shift_chrome.dart';
import 'package:serviceradar_mobile/widgets/shift_rows.dart';
import 'package:serviceradar_mobile/widgets/shift_states.dart';

/// Alerts screen matching the approved Shift mockup:
/// - Borderless condensed [ShiftPageHeader] with circular search/filter/select buttons
/// - [ShiftPillSegmentedControl] (`Open`, `Unack`, `Acked`, `Snoozed`)
/// - Full-bleed crimson hero band for the top unacknowledged high-priority alert
/// - Hairline-separated grouped sections (`Also not acknowledged`, `Acknowledged`, `Snoozed`)
/// - Batch Acknowledge with 5-second [ShiftUndoBar] and single-shot 404 banner
class AlertsScreen extends ConsumerStatefulWidget {
  const AlertsScreen({super.key, this.onOpenAlert});

  final ValueChanged<AlertRecord>? onOpenAlert;

  @override
  ConsumerState<AlertsScreen> createState() => _AlertsScreenState();
}

class _AlertsScreenState extends ConsumerState<AlertsScreen> {
  bool _selecting = false;
  bool _searching = false;
  final TextEditingController _searchController = TextEditingController();
  final Set<String> _selectedIds = <String>{};

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  void _toggleSelectionMode() {
    setState(() {
      _selecting = !_selecting;
      _selectedIds.clear();
    });
  }

  void _toggleSearch() {
    setState(() {
      _searching = !_searching;
      if (!_searching) _searchController.clear();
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

  String _relativeAge(DateTime? timestamp, DateTime now) {
    if (timestamp == null) return '';
    final diff = now.difference(timestamp);
    if (diff.isNegative || diff.inMinutes < 1) return 'now';
    if (diff.inMinutes < 60) return '${diff.inMinutes} min';
    if (diff.inHours < 24) return '${diff.inHours} h';
    return '${diff.inDays} d';
  }

  bool _matchesQuery(AlertRecord alert, String query) {
    if (query.isEmpty) return true;
    final q = query.toLowerCase();
    return alert.title.toLowerCase().contains(q) ||
        (alert.deviceUid?.toLowerCase().contains(q) ?? false) ||
        _severityWord(alert.severity).toLowerCase().contains(q);
  }

  Widget _buildSeverityIcon(ShiftPalette palette, AlertSeverity severity) {
    return switch (severity) {
      AlertSeverity.emergency || AlertSeverity.critical => Icon(
        Icons.report_rounded,
        size: 24,
        color: palette.status.critical.fill,
      ),
      AlertSeverity.warning => Icon(
        Icons.warning_rounded,
        size: 24,
        color: palette.status.warning.fill,
      ),
      AlertSeverity.info || AlertSeverity.unknown => Icon(
        Icons.info_rounded,
        size: 24,
        color: palette.colors.muted,
      ),
    };
  }

  Widget _buildHeroBand(ShiftPalette palette, AlertRecord alert, DateTime now) {
    final startLabel = alert.triggeredAt != null
        ? formatShortTime(alert.triggeredAt!)
        : '';
    final age = _relativeAge(alert.triggeredAt, now);
    final subtitleParts = <String>[
      if (alert.deviceUid != null && alert.deviceUid!.isNotEmpty)
        alert.deviceUid!,
      _severityWord(alert.severity),
      if (age.isNotEmpty) 'for $age',
    ];

    return Container(
      key: ValueKey<String>('alert_row_${alert.id}'),
      width: double.infinity,
      color: palette.field.critical,
      padding: const EdgeInsets.fromLTRB(
        ShiftSpacing.side,
        ShiftSpacing.medium,
        ShiftSpacing.side,
        ShiftSpacing.medium,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Icon(Icons.report_rounded, size: 26, color: palette.field.ink),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      alert.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: ShiftTypography.narrow.bandTitle.toTextStyle(
                        color: palette.field.ink,
                        platform: palette.platform,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitleParts.join(', '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ShiftTypography.detail.toTextStyle(
                        color: palette.field.muted,
                        platform: palette.platform,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          SizedBox(
            height: 10,
            width: double.infinity,
            child: CustomPaint(
              painter: _HeroTimelinePainter(
                lineColor: palette.field.ink.withValues(alpha: 0.48),
                barColor: palette.field.ink,
              ),
            ),
          ),
          const SizedBox(height: 4),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: <Widget>[
              Text(
                startLabel,
                style: ShiftTypography.caption.toTextStyle(
                  color: palette.field.muted,
                  platform: palette.platform,
                ),
              ),
              Text(
                'now',
                style: ShiftTypography.caption.toTextStyle(
                  color: palette.field.ink,
                  platform: palette.platform,
                  weightOverride: FontWeight.w600,
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Row(
            children: <Widget>[
              Expanded(
                child: FilledButton(
                  key: const ValueKey<String>('alerts_hero_ack_button'),
                  style: FilledButton.styleFrom(
                    backgroundColor: palette.field.ink,
                    foregroundColor: palette.field.onCriticalButton,
                    shape: const StadiumBorder(),
                    minimumSize: Size(palette.minTapTarget, 48),
                    elevation: 0,
                  ),
                  onPressed: () {
                    ref.read(alertsControllerProvider.notifier).stageBatchAck(
                      <String>[alert.id],
                    );
                  },
                  child: const Text('Acknowledge'),
                ),
              ),
              const SizedBox(width: ShiftSpacing.betweenButtons),
              FilledButton(
                key: const ValueKey<String>('alerts_hero_open_button'),
                style: FilledButton.styleFrom(
                  backgroundColor: palette.field.selected,
                  foregroundColor: palette.field.ink,
                  shape: const StadiumBorder(),
                  minimumSize: Size(palette.minTapTarget, 48),
                  padding: const EdgeInsets.symmetric(horizontal: 22),
                  elevation: 0,
                ),
                onPressed: () => widget.onOpenAlert?.call(alert),
                child: const Text('Open'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildAlertRow(
    ShiftPalette palette,
    AlertRecord alert,
    DateTime now, {
    required bool showDivider,
  }) {
    final selected = _selectedIds.contains(alert.id);
    final selectable = alert.status.isUnacknowledgedOpen;
    final ageLabel = _relativeAge(alert.triggeredAt, now);
    final subtitleParts = <String>[
      _severityWord(alert.severity),
      if (alert.deviceUid != null && alert.deviceUid!.isNotEmpty)
        alert.deviceUid!,
    ];

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        InkWell(
          key: ValueKey<String>('alert_row_${alert.id}'),
          onTap: _selecting
              ? (selectable ? () => _toggleAlertSelection(alert.id) : null)
              : () => widget.onOpenAlert?.call(alert),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: ShiftSpacing.side,
              vertical: 14,
            ),
            child: Row(
              children: <Widget>[
                if (_selecting)
                  Padding(
                    padding: const EdgeInsets.only(right: 12),
                    child: Checkbox(
                      value: selected,
                      onChanged: selectable
                          ? (_) => _toggleAlertSelection(alert.id)
                          : null,
                    ),
                  )
                else
                  Padding(
                    padding: const EdgeInsets.only(right: 14),
                    child: _buildSeverityIcon(palette, alert.severity),
                  ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        alert.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ShiftTypography.body
                            .toTextStyle(
                              color: palette.colors.ink,
                              platform: palette.platform,
                            )
                            .copyWith(fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitleParts.join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ShiftTypography.detail.toTextStyle(
                          color: palette.colors.muted,
                          platform: palette.platform,
                        ),
                      ),
                    ],
                  ),
                ),
                if (ageLabel.isNotEmpty) ...<Widget>[
                  const SizedBox(width: ShiftSpacing.small),
                  Text(
                    ageLabel,
                    style: ShiftTypography.detail.toTextStyle(
                      color: palette.colors.muted,
                      platform: palette.platform,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        if (showDivider)
          ShiftHairlineDivider(
            indent: _selecting
                ? ShiftSpacing.side + 44
                : ShiftSpacing.side + 38,
          ),
      ],
    );
  }

  List<Widget> _buildAlertListItems(
    ShiftPalette palette,
    AlertsState state,
    List<AlertRecord> filtered,
    DateTime now,
  ) {
    final query = _searchController.text.trim();
    AlertRecord? heroAlert;
    if (!_selecting &&
        query.isEmpty &&
        (state.filter == AlertFilter.open ||
            state.filter == AlertFilter.unacknowledged)) {
      for (final candidate in filtered) {
        if (candidate.status.isUnacknowledgedOpen &&
            !candidate.isSnoozedAt(now) &&
            candidate.severity.isHighPriority) {
          heroAlert = candidate;
          break;
        }
      }
    }

    final rest = heroAlert != null
        ? [
            for (final a in filtered)
              if (a.id != heroAlert.id) a,
          ]
        : filtered;
    final items = <Widget>[];

    if (heroAlert != null) {
      items.add(_buildHeroBand(palette, heroAlert, now));
    }

    if (state.filter == AlertFilter.open) {
      final unack = [
        for (final a in rest)
          if (a.status.isUnacknowledgedOpen && !a.isSnoozedAt(now)) a,
      ];
      final acked = [
        for (final a in rest)
          if (a.status == AlertStatus.acknowledged && !a.isSnoozedAt(now)) a,
      ];
      final snoozed = [
        for (final a in rest)
          if (a.isSnoozedAt(now)) a,
      ];

      if (unack.isNotEmpty) {
        items.add(
          ShiftSectionHeader(
            title: heroAlert != null
                ? 'Also not acknowledged'
                : 'Not acknowledged',
          ),
        );
        for (var i = 0; i < unack.length; i++) {
          items.add(
            _buildAlertRow(
              palette,
              unack[i],
              now,
              showDivider: i < unack.length - 1,
            ),
          );
        }
      }
      if (acked.isNotEmpty) {
        items.add(const ShiftSectionHeader(title: 'Acknowledged'));
        for (var i = 0; i < acked.length; i++) {
          items.add(
            _buildAlertRow(
              palette,
              acked[i],
              now,
              showDivider: i < acked.length - 1,
            ),
          );
        }
      }
      if (snoozed.isNotEmpty) {
        items.add(const ShiftSectionHeader(title: 'Snoozed'));
        for (var i = 0; i < snoozed.length; i++) {
          items.add(
            _buildAlertRow(
              palette,
              snoozed[i],
              now,
              showDivider: i < snoozed.length - 1,
            ),
          );
        }
      }
      return items;
    }

    for (var i = 0; i < rest.length; i++) {
      items.add(
        _buildAlertRow(palette, rest[i], now, showDivider: i < rest.length - 1),
      );
    }
    return items;
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final now = ref.watch(clockProvider).now();
    final state = ref.watch(alertsControllerProvider);
    final query = _searchController.text.trim();
    final filtered = [
      for (final a in state.filteredAt(now))
        if (_matchesQuery(a, query)) a,
    ];
    final openCount = state.openAlertCount;
    final unackCount = state.unacknowledgedCountAt(now);
    final bottomClearance = 108.0 + MediaQuery.paddingOf(context).bottom;

    final listItems = _buildAlertListItems(palette, state, filtered, now);

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: SafeArea(
        bottom: false,
        child: Column(
          children: <Widget>[
            ShiftPageHeader(
              title: _selecting ? '${_selectedIds.length} selected' : 'Alerts',
              trailing: _selecting
                  ? <Widget>[
                      FilledButton(
                        key: const ValueKey<String>('alerts_batch_ack_button'),
                        style: FilledButton.styleFrom(
                          backgroundColor: palette.colors.brandFill,
                          foregroundColor: palette.colors.onBrand,
                          shape: const StadiumBorder(),
                          minimumSize: const Size(0, 40),
                        ),
                        onPressed: _selectedIds.isEmpty
                            ? null
                            : _stageSelectedAck,
                        child: const Text('Acknowledge'),
                      ),
                      ShiftCircleButton(
                        icon: Icons.close_rounded,
                        tooltip: 'Cancel selection',
                        onPressed: _toggleSelectionMode,
                      ),
                    ]
                  : <Widget>[
                      if (unackCount > 0)
                        ShiftCircleButton(
                          key: const ValueKey<String>(
                            'alerts_select_mode_button',
                          ),
                          icon: Icons.checklist_rounded,
                          tooltip: 'Select alerts',
                          onPressed: _toggleSelectionMode,
                        ),
                      ShiftCircleButton(
                        icon: _searching
                            ? Icons.close_rounded
                            : Icons.search_rounded,
                        tooltip: _searching ? 'Close search' : 'Search alerts',
                        onPressed: _toggleSearch,
                      ),
                    ],
            ),
            if (_searching)
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  ShiftSpacing.side,
                  0,
                  ShiftSpacing.side,
                  ShiftSpacing.small,
                ),
                child: ShiftPillSearchField(
                  controller: _searchController,
                  hintText: 'Search alerts or devices',
                  onChanged: (_) => setState(() {}),
                ),
              ),
            if (state.isOffline)
              ShiftStaleBanner(since: state.lastUpdatedAt, offline: true),
            if (state.routeMissingBannerVisible)
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  ShiftSpacing.side,
                  ShiftSpacing.xsmall,
                  ShiftSpacing.side,
                  0,
                ),
                child: ShiftAlert404Banner(name: state.serverName),
              ),
            if (state.notice != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  ShiftSpacing.side,
                  ShiftSpacing.xsmall,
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
                ShiftSpacing.xsmall,
                ShiftSpacing.side,
                ShiftSpacing.medium,
              ),
              child: ShiftPillSegmentedControl<AlertFilter>(
                key: const ValueKey<String>('alerts_filter_segmented'),
                selected: state.filter,
                options: <ShiftSegmentOption<AlertFilter>>[
                  ShiftSegmentOption<AlertFilter>(
                    value: AlertFilter.open,
                    label: 'Open $openCount',
                  ),
                  ShiftSegmentOption<AlertFilter>(
                    value: AlertFilter.unacknowledged,
                    label: 'Unack $unackCount',
                  ),
                  const ShiftSegmentOption<AlertFilter>(
                    value: AlertFilter.acknowledged,
                    label: 'Acked',
                  ),
                  const ShiftSegmentOption<AlertFilter>(
                    value: AlertFilter.snoozed,
                    label: 'Snoozed',
                  ),
                ],
                onChanged: (next) {
                  setState(_selectedIds.clear);
                  ref.read(alertsControllerProvider.notifier).setFilter(next);
                },
              ),
            ),
            Expanded(
              child: state.isLoading && state.alerts.isEmpty
                  ? ListView(
                      padding: const EdgeInsets.all(ShiftSpacing.side),
                      children: <Widget>[
                        ShiftSkeleton.block(height: 112),
                        const SizedBox(height: ShiftSpacing.medium),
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
                        AlertFilter.unacknowledged =>
                          'No unacknowledged alerts',
                        AlertFilter.acknowledged => 'No acknowledged alerts',
                        AlertFilter.snoozed => 'No snoozed alerts',
                      },
                      message: 'Pull down to check for new alerts.',
                    )
                  : RefreshIndicator(
                      onRefresh: () =>
                          ref.read(alertsControllerProvider.notifier).refresh(),
                      child: ListView(
                        padding: EdgeInsets.only(bottom: bottomClearance),
                        children: listItems,
                      ),
                    ),
            ),
            if (state.pendingBatchAck != null)
              Padding(
                padding: EdgeInsets.fromLTRB(
                  ShiftSpacing.side,
                  ShiftSpacing.small,
                  ShiftSpacing.side,
                  92 + MediaQuery.paddingOf(context).bottom,
                ),
                child: ShiftUndoBar(
                  key: ObjectKey(state.pendingBatchAck),
                  message: state.pendingBatchAck!.alertIds.length == 1
                      ? '1 alert acknowledged'
                      : '${state.pendingBatchAck!.alertIds.length} alerts acknowledged',
                  onUndo: () => ref
                      .read(alertsControllerProvider.notifier)
                      .undoBatchAck(),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _HeroTimelinePainter extends CustomPainter {
  const _HeroTimelinePainter({required this.lineColor, required this.barColor});

  final Color lineColor;
  final Color barColor;

  @override
  void paint(Canvas canvas, Size size) {
    final cy = size.height / 2;
    final splitX = size.width * 0.72;
    canvas.drawLine(
      Offset(0, cy),
      Offset(splitX, cy),
      Paint()
        ..color = lineColor
        ..strokeWidth = 1.5,
    );
    canvas.drawRect(
      Rect.fromLTRB(splitX, cy - 3.5, size.width, cy + 3.5),
      Paint()..color = barColor,
    );
  }

  @override
  bool shouldRepaint(covariant _HeroTimelinePainter oldDelegate) {
    return oldDelegate.lineColor != lineColor ||
        oldDelegate.barColor != barColor;
  }
}
