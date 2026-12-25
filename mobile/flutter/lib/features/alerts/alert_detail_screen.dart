import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/app/router.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/features/alerts/alert_anomaly_section.dart';
import 'package:serviceradar_mobile/features/home/home_state_model.dart';
import 'package:serviceradar_mobile/features/scale/scale_anomaly_detail.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';
import 'package:serviceradar_mobile/widgets/device_icon_widget.dart';
import 'package:serviceradar_mobile/widgets/shift_chrome.dart';
import 'package:serviceradar_mobile/widgets/shift_rows.dart';
import 'package:serviceradar_mobile/widgets/shift_states.dart';

/// Snooze presets supported by the alert detail screen.
const List<(String, Duration)> alertSnoozePresets = <(String, Duration)>[
  ('15m', Duration(minutes: 15)),
  ('1h', Duration(hours: 1)),
  ('4h', Duration(hours: 4)),
  ('24h', Duration(hours: 24)),
];

/// Alert detail screen matching the approved Shift alert composition:
/// - Full-bleed edge-to-edge severity header (no Material AppBar)
/// - Aligned multi-lane diagnostic timeline with post-trigger wash
/// - Hairline-separated affected device row and event timeline
/// - Floating bottom action bar (`Acknowledge` / `Resolve`, Snooze, More)
///
/// Explicitly excludes on-call plans, assignees, causes, runbooks, and alert
/// comments (even if present in [AlertRecord.metadata]).
class AlertDetailScreen extends ConsumerStatefulWidget {
  const AlertDetailScreen({
    super.key,
    required this.alertId,
    this.initialAlert,
    this.devicePresenceOverride,
    this.onOpenDevice,
    this.loadAnomalyChart,
    this.resolveDeviceHostname,
  });

  final String alertId;
  final AlertRecord? initialAlert;
  final DevicePresence? devicePresenceOverride;
  final ValueChanged<String>? onOpenDevice;
  final Future<ScaleAnomalyItem?> Function(
    AlertRecord alert,
    AlertAnomalyContext ctx,
  )?
  loadAnomalyChart;
  final Future<String?> Function(String deviceUid)? resolveDeviceHostname;

  @override
  ConsumerState<AlertDetailScreen> createState() => _AlertDetailScreenState();
}

class _AlertDetailScreenState extends ConsumerState<AlertDetailScreen> {
  bool _actionInFlight = false;
  AlertRecord? _latest;
  bool _deleted = false;
  String? _presenceRequestedFor;
  String? _hostnameRequestedFor;
  String? _resolvedDeviceHostname;
  String? _anomalyRequestedFor;
  bool _anomalyLoading = false;
  bool _anomalyFailed = false;
  ScaleAnomalyItem? _anomalyItem;

  @override
  void didUpdateWidget(covariant AlertDetailScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.alertId != widget.alertId) {
      _latest = null;
      _deleted = false;
      _presenceRequestedFor = null;
      _hostnameRequestedFor = null;
      _resolvedDeviceHostname = null;
      _anomalyRequestedFor = null;
      _anomalyLoading = false;
      _anomalyFailed = false;
      _anomalyItem = null;
    }
  }

  Future<List<Map<String, Object?>>> _runSessionSrql(String query) async {
    final session = ref.read(activeApiSessionProvider).value;
    if (session == null) return const <Map<String, Object?>>[];
    final api = ref.read(serviceRadarApiProvider);
    final res = await session.auth.run(
      (token) => api.runSrqlQuery(
        baseUri: session.baseUri,
        accessToken: token,
        query: query,
      ),
    );
    return res.results;
  }

  Future<void> _resolveHostname(String deviceUid) async {
    String? resolved;
    try {
      final override = widget.resolveDeviceHostname;
      if (override != null) {
        resolved = await override(deviceUid);
      } else if (isRawSrDeviceId(deviceUid) || deviceUid.startsWith('sr:')) {
        final rows = await _runSessionSrql(
          SrqlQueryBuilder.deviceNames(<String>[deviceUid], limit: 2),
        );
        if (rows.isNotEmpty) {
          final label = formatDisplayDeviceLabel(
            hostname: asString(rows.first['hostname']),
            displayName:
                asString(rows.first['name']) ??
                asString(rows.first['display_name']),
            ip: asString(rows.first['ip']),
            fallback: '',
          );
          if (label.isNotEmpty) resolved = label;
        }
      }
    } catch (_) {
      resolved = null;
    }
    if (!mounted || _hostnameRequestedFor != deviceUid) return;
    if (resolved != null && resolved.trim().isNotEmpty) {
      setState(() => _resolvedDeviceHostname = resolved!.trim());
    }
  }

  Future<void> _loadAnomaly(AlertRecord alert, AlertAnomalyContext ctx) async {
    final key = alert.id;
    final override = widget.loadAnomalyChart;
    final hasSession = ref.read(activeApiSessionProvider).value != null;
    if (override == null && !hasSession) {
      if (mounted && _anomalyRequestedFor == key) {
        setState(() {
          _anomalyLoading = false;
          _anomalyFailed = false;
          _anomalyItem = ctx.toScaleAnomalyItem();
        });
      }
      return;
    }
    setState(() {
      _anomalyLoading = true;
      _anomalyFailed = false;
    });
    try {
      final loaded = override != null
          ? await override(alert, ctx)
          : await loadAlertAnomalyChart(alert, ctx, runQuery: _runSessionSrql);
      if (!mounted || _anomalyRequestedFor != key) return;
      setState(() {
        _anomalyItem = loaded;
        _anomalyLoading = false;
        _anomalyFailed = false;
        final loadedName = loaded?.deviceName?.trim();
        if (_resolvedDeviceHostname == null &&
            loadedName != null &&
            loadedName.isNotEmpty &&
            !isRawSrDeviceId(loadedName)) {
          _resolvedDeviceHostname = loadedName;
        }
      });
    } catch (_) {
      if (!mounted || _anomalyRequestedFor != key) return;
      setState(() {
        _anomalyLoading = false;
        _anomalyFailed = true;
      });
    }
  }

  Future<void> _resolvePresence(String deviceUid) async {
    final controller = ref.read(alertsControllerProvider.notifier);
    await controller.resolveDevicePresence(deviceUid);
    if (!mounted || _presenceRequestedFor != deviceUid) return;
    if (ref.read(alertsControllerProvider).devicePresenceFor(deviceUid) ==
        DevicePresence.unknown) {
      _presenceRequestedFor = null;
    }
  }

  Future<void> _perform({
    required String alertId,
    required AlertActionType action,
    Duration? snoozeDuration,
  }) async {
    if (_actionInFlight || _deleted || !mounted) return;
    setState(() => _actionInFlight = true);
    try {
      final result = await ref
          .read(alertsControllerProvider.notifier)
          .performAction(
            alertId: alertId,
            action: action,
            snoozeDuration: snoozeDuration,
          );
      if (!mounted) return;
      switch (result) {
        case AlertActionApplied(:final alert):
          setState(() => _latest = alert);
        case AlertActionNotFound(kind: AlertNotFoundKind.alertDeleted):
          setState(() => _deleted = true);
        case AlertActionNotFound(kind: AlertNotFoundKind.routeMissing):
        case null:
          break;
      }
    } finally {
      if (mounted) setState(() => _actionInFlight = false);
    }
  }

  Future<void> _showSnoozePicker(
    BuildContext context,
    WidgetRef ref,
    AlertRecord alert,
  ) async {
    final palette = ShiftPalette.of(context);
    final selected = await showModalBottomSheet<Duration>(
      context: context,
      useSafeArea: true,
      backgroundColor: palette.colors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(ShiftRadii.sheet),
        ),
      ),
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            const _SheetDragHandle(),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                ShiftSpacing.small,
                ShiftSpacing.side,
                ShiftSpacing.small,
              ),
              child: Text(
                'Snooze alert',
                style: ShiftTypography.narrow.sheetTitle.toTextStyle(
                  color: palette.colors.ink,
                  platform: palette.platform,
                ),
              ),
            ),
            for (final (label, duration) in alertSnoozePresets) ...<Widget>[
              ShiftRow(
                key: ValueKey<String>('snooze_option_$label'),
                title: label,
                onTap: () => Navigator.of(context).pop(duration),
              ),
              const ShiftHairlineDivider(),
            ],
            const SizedBox(height: ShiftSpacing.small),
          ],
        ),
      ),
    );
    if (selected != null) {
      await _perform(
        alertId: alert.id,
        action: AlertActionType.snooze,
        snoozeDuration: selected,
      );
    }
  }

  Future<void> _showMoreSheet(
    BuildContext context,
    WidgetRef ref,
    AlertRecord alert,
    DevicePresence devicePresence,
    bool isSnoozed,
  ) async {
    final palette = ShiftPalette.of(context);
    final action = await showModalBottomSheet<_MoreAlertAction>(
      context: context,
      useSafeArea: true,
      backgroundColor: palette.colors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(ShiftRadii.sheet),
        ),
      ),
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            const _SheetDragHandle(),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                ShiftSpacing.small,
                ShiftSpacing.side,
                ShiftSpacing.small,
              ),
              child: Text(
                'More actions',
                style: ShiftTypography.narrow.sheetTitle.toTextStyle(
                  color: palette.colors.ink,
                  platform: palette.platform,
                ),
              ),
            ),
            if (alert.isOpen && alert.status.isUnacknowledgedOpen) ...<Widget>[
              ShiftRow(
                key: const ValueKey<String>('alert_detail_resolve_button'),
                title: 'Resolve',
                subtitle: 'Close this alert now',
                leading: Icon(
                  Icons.check_circle_outline_rounded,
                  color: palette.colors.ink,
                ),
                onTap: () =>
                    Navigator.of(context).pop(_MoreAlertAction.resolve),
              ),
              const ShiftHairlineDivider(),
            ],
            if (alert.isOpen && isSnoozed) ...<Widget>[
              ShiftRow(
                title: 'Unsnooze',
                subtitle: 'Resume notifications for this alert',
                leading: Icon(
                  Icons.notifications_active_outlined,
                  color: palette.colors.ink,
                ),
                onTap: () =>
                    Navigator.of(context).pop(_MoreAlertAction.unsnooze),
              ),
              const ShiftHairlineDivider(),
            ],
            ShiftRow(
              title: 'Copy alert ID',
              subtitle: alert.id,
              leading: Icon(Icons.copy_rounded, color: palette.colors.ink),
              onTap: () => Navigator.of(context).pop(_MoreAlertAction.copyId),
            ),
            const SizedBox(height: ShiftSpacing.small),
          ],
        ),
      ),
    );
    if (!context.mounted || action == null) return;
    switch (action) {
      case _MoreAlertAction.resolve:
        await _handleResolve(context, ref, alert, devicePresence);
      case _MoreAlertAction.unsnooze:
        await _perform(alertId: alert.id, action: AlertActionType.unsnooze);
      case _MoreAlertAction.copyId:
        await _copyText(context, alert.id, 'Copied alert ID');
    }
  }

  Future<void> _copyText(
    BuildContext context,
    String text,
    String confirmation,
  ) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(confirmation)));
  }

  Future<void> _handleResolve(
    BuildContext context,
    WidgetRef ref,
    AlertRecord alert,
    DevicePresence devicePresence,
  ) async {
    if (devicePresence == DevicePresence.offline) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          key: const ValueKey<String>('resolve_offline_device_dialog'),
          title: const Text('Resolve while device is offline?'),
          content: const Text(
            'The affected device is currently offline. Resolve this alert anyway?',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              key: const ValueKey<String>('resolve_confirm_button'),
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Resolve'),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    }

    await _perform(alertId: alert.id, action: AlertActionType.resolve);
  }

  String _severityLabel(AlertSeverity severity) => switch (severity) {
    AlertSeverity.emergency => 'Emergency',
    AlertSeverity.critical => 'Critical',
    AlertSeverity.warning => 'Warning',
    AlertSeverity.info => 'Info',
    AlertSeverity.unknown => 'Unknown',
  };

  String _formatDuration(Duration duration) {
    if (duration.isNegative || duration.inMinutes < 1) return 'under 1 min';
    if (duration.inMinutes < 60) return '${duration.inMinutes} min';
    final hours = duration.inHours;
    final mins = duration.inMinutes % 60;
    if (hours < 24) {
      return mins == 0 ? '$hours h' : '$hours h $mins min';
    }
    return '${duration.inDays} d';
  }

  String _buildSummarySentence(
    AlertRecord alert,
    DateTime now,
    bool isSnoozed,
  ) {
    final parts = <String>[];
    final severityWord = _severityLabel(alert.severity);
    if (alert.triggeredAt != null && alert.isOpen) {
      final age = _formatDuration(now.difference(alert.triggeredAt!));
      parts.add('$severityWord, for $age.');
    } else {
      parts.add('$severityWord.');
    }
    if (alert.resolvedAt != null) {
      parts.add('Resolved at ${formatShortTime(alert.resolvedAt!)}.');
    } else if (isSnoozed && alert.snoozeUntil != null) {
      parts.add('Snoozed until ${formatShortTime(alert.snoozeUntil!)}.');
    } else if (alert.acknowledgedAt != null) {
      parts.add('Acknowledged at ${formatShortTime(alert.acknowledgedAt!)}.');
    } else if (alert.escalatedAt != null) {
      parts.add(
        'Escalated at ${formatShortTime(alert.escalatedAt!)}, not acknowledged.',
      );
    } else if (alert.status.isUnacknowledgedOpen) {
      parts.add('Not acknowledged.');
    }
    final desc = alert.description?.trim();
    if (desc != null && desc.isNotEmpty) {
      parts.add(desc);
    }
    return parts.join(' ');
  }

  String _buildDeviceSubtitle({
    required DevicePresence devicePresence,
    required String deviceUid,
    String? resolvedHostname,
  }) {
    final presenceLabel = switch (devicePresence) {
      DevicePresence.offline => 'Offline',
      DevicePresence.online => 'Online',
      DevicePresence.notSeenOver30Days => 'Not seen in 30 days',
      DevicePresence.unknown => 'Affected device',
    };
    if (resolvedHostname != null &&
        resolvedHostname.trim().isNotEmpty &&
        isRawSrDeviceId(deviceUid)) {
      return '$presenceLabel · ${formatShortDeviceId(deviceUid)}';
    }
    return presenceLabel;
  }

  String _inferDeviceKind(String deviceUid) {
    final lower = deviceUid.toLowerCase();
    if (lower.contains('sw')) return 'switch';
    if (lower.contains('gw') ||
        lower.contains('router') ||
        lower.contains('rtr')) {
      return 'router';
    }
    if (lower.contains('ap') || lower.contains('wifi')) return 'access-point';
    if (lower.contains('cam')) return 'camera';
    if (lower.contains('ups')) return 'ups';
    if (lower.contains('fw')) return 'firewall';
    if (lower.contains('srv') ||
        lower.contains('db') ||
        lower.contains('host')) {
      return 'server';
    }
    return 'unknown';
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final now = ref.watch(clockProvider).now();
    final state = ref.watch(alertsControllerProvider);
    final alert = _deleted
        ? null
        : state.findById(widget.alertId) ?? _latest ?? widget.initialAlert;

    if (alert == null) {
      return Scaffold(
        backgroundColor: palette.colors.canvas,
        body: SafeArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  ShiftSpacing.side,
                  ShiftSpacing.small,
                  ShiftSpacing.side,
                  0,
                ),
                child: ShiftCircleButton(
                  icon: Icons.chevron_left_rounded,
                  tooltip: 'Back',
                  size: 40,
                  onPressed: () => Navigator.of(context).maybePop(),
                ),
              ),
              Expanded(
                child: ShiftEmptyView(
                  title: 'Alert not found',
                  message:
                      state.notice ??
                      'It may have already been resolved or removed.',
                ),
              ),
            ],
          ),
        ),
      );
    }

    final isSnoozed = alert.isSnoozedAt(now);
    final devicePresence =
        widget.devicePresenceOverride ??
        state.devicePresenceFor(alert.deviceUid);
    final presenceUid = alert.deviceUid;
    if (widget.devicePresenceOverride == null &&
        devicePresence == DevicePresence.unknown &&
        presenceUid != null &&
        presenceUid.isNotEmpty &&
        _presenceRequestedFor != presenceUid) {
      _presenceRequestedFor = presenceUid;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        unawaited(_resolvePresence(presenceUid));
      });
    }
    if (presenceUid != null &&
        presenceUid.isNotEmpty &&
        _hostnameRequestedFor != presenceUid &&
        (widget.resolveDeviceHostname != null ||
            isRawSrDeviceId(presenceUid) ||
            presenceUid.startsWith('sr:'))) {
      _hostnameRequestedFor = presenceUid;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        unawaited(_resolveHostname(presenceUid));
      });
    }
    final anomalyCtx = extractAlertAnomalyContext(alert);
    if (anomalyCtx != null && _anomalyRequestedFor != alert.id) {
      _anomalyRequestedFor = alert.id;
      _anomalyLoading =
          widget.loadAnomalyChart != null ||
          ref.read(activeApiSessionProvider).value != null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        unawaited(_loadAnomaly(alert, anomalyCtx));
      });
    }
    final isSolidCrimson =
        alert.status.isUnacknowledgedOpen && alert.severity.isHighPriority;
    final overlayStyle = isSolidCrimson || palette.brightness == Brightness.dark
        ? SystemUiOverlayStyle.light
        : SystemUiOverlayStyle.dark;

    final timelineRows = <(String, String)>[
      if (alert.triggeredAt != null)
        ('Triggered', formatShortTime(alert.triggeredAt!)),
      if (alert.escalatedAt != null)
        ('Escalated', formatShortTime(alert.escalatedAt!)),
      if (alert.acknowledgedAt != null)
        ('Acknowledged', formatShortTime(alert.acknowledgedAt!)),
      if (alert.snoozeUntil != null && isSnoozed)
        ('Snoozed until', formatShortTime(alert.snoozeUntil!)),
      if (alert.resolvedAt != null)
        ('Resolved', formatShortTime(alert.resolvedAt!)),
    ];

    final summary = _buildSummarySentence(alert, now, isSnoozed);
    final hasMetric =
        alert.metricName != null &&
        alert.metricName!.trim().isNotEmpty &&
        alert.metricValue != null;
    final hasTimeline = alert.triggeredAt != null || hasMetric;
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    final listBottomPadding = alert.isOpen
        ? 108.0 + bottomInset
        : 32.0 + bottomInset;

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: overlayStyle,
      child: Scaffold(
        backgroundColor: palette.colors.canvas,
        body: Stack(
          children: <Widget>[
            ListView(
              padding: EdgeInsets.only(bottom: listBottomPadding),
              children: <Widget>[
                _AlertDetailHeader(
                  alert: alert,
                  isSolidCrimson: isSolidCrimson,
                  summary: summary,
                  onBack: () => Navigator.of(context).maybePop(),
                  onShare: () => _copyText(
                    context,
                    '${_severityLabel(alert.severity)}: ${alert.title} (${alert.id})',
                    'Copied alert summary',
                  ),
                ),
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
                      key: const ValueKey<String>('alert_detail_notice_banner'),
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
                if (anomalyCtx != null)
                  AlertAnomalySection(
                    alert: alert,
                    anomaly: anomalyCtx,
                    item: _anomalyItem,
                    loading: _anomalyLoading,
                    failed: _anomalyFailed,
                    now: now,
                  )
                else if (hasTimeline)
                  _AlertDiagnosticTimeline(
                    alert: alert,
                    now: now,
                    isSnoozed: isSnoozed,
                    durationLabel: alert.triggeredAt != null
                        ? _formatDuration(
                            (alert.resolvedAt ?? now).difference(
                              alert.triggeredAt!,
                            ),
                          )
                        : null,
                  ),
                if (alert.deviceUid != null &&
                    alert.deviceUid!.isNotEmpty) ...<Widget>[
                  const ShiftHairlineDivider(indent: 0),
                  ShiftRow(
                    key: const ValueKey<String>('alert_detail_device_row'),
                    title: formatDisplayDeviceLabel(
                      hostname: _resolvedDeviceHostname,
                      deviceUid: alert.deviceUid,
                    ),
                    subtitle: _buildDeviceSubtitle(
                      devicePresence: devicePresence,
                      deviceUid: alert.deviceUid!,
                      resolvedHostname: _resolvedDeviceHostname,
                    ),
                    leading: DeviceIconWidget(
                      kind: _inferDeviceKind(
                        _resolvedDeviceHostname ?? alert.deviceUid!,
                      ),
                      size: 26,
                      color: devicePresence == DevicePresence.offline
                          ? palette.status.critical.fill
                          : palette.colors.muted,
                      badge: devicePresence == DevicePresence.offline
                          ? DeviceBadgeStatus.offline
                          : DeviceBadgeStatus.none,
                    ),
                    trailing: widget.onOpenDevice != null
                        ? ShiftTrailing.chevron
                        : ShiftTrailing.none,
                    onTap: widget.onOpenDevice != null
                        ? () => widget.onOpenDevice!(alert.deviceUid!)
                        : null,
                  ),
                  const ShiftHairlineDivider(),
                ],
                if (timelineRows.isNotEmpty || hasMetric) ...<Widget>[
                  const ShiftSectionHeader(title: 'Timeline & details'),
                  for (final (label, value) in timelineRows) ...<Widget>[
                    ShiftRow(title: label, value: value),
                    const ShiftHairlineDivider(),
                  ],
                  if (hasMetric) ...<Widget>[
                    ShiftRow(
                      title: alert.metricName!,
                      subtitle: alert.thresholdValue != null
                          ? 'Threshold ${alert.comparison ?? ''}${alert.thresholdValue}'
                                .trim()
                          : null,
                      value: '${alert.metricValue}',
                    ),
                    const ShiftHairlineDivider(),
                  ],
                ],
              ],
            ),
            if (alert.isOpen)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: _AlertFloatingActionBar(
                  alert: alert,
                  isSnoozed: isSnoozed,
                  onAcknowledge: () => _perform(
                    alertId: alert.id,
                    action: AlertActionType.acknowledge,
                  ),
                  onResolve: () =>
                      _handleResolve(context, ref, alert, devicePresence),
                  onSnoozeOrUnsnooze: isSnoozed
                      ? () => _perform(
                          alertId: alert.id,
                          action: AlertActionType.unsnooze,
                        )
                      : () => _showSnoozePicker(context, ref, alert),
                  onMore: () => _showMoreSheet(
                    context,
                    ref,
                    alert,
                    devicePresence,
                    isSnoozed,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

enum _MoreAlertAction { resolve, unsnooze, copyId }

class _SheetDragHandle extends StatelessWidget {
  const _SheetDragHandle();

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Center(
      child: Container(
        margin: const EdgeInsets.only(top: 10, bottom: 4),
        width: 38,
        height: 4,
        decoration: BoxDecoration(
          color: palette.colors.outline.withValues(alpha: 0.45),
          borderRadius: BorderRadius.circular(999),
        ),
      ),
    );
  }
}

class _AlertDetailHeader extends StatelessWidget {
  const _AlertDetailHeader({
    required this.alert,
    required this.isSolidCrimson,
    required this.summary,
    required this.onBack,
    required this.onShare,
  });

  final AlertRecord alert;
  final bool isSolidCrimson;
  final String summary;
  final VoidCallback onBack;
  final VoidCallback onShare;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final isAckCritical =
        alert.isOpen &&
        !alert.status.isUnacknowledgedOpen &&
        alert.severity.isHighPriority;
    final isWarning = alert.isOpen && alert.severity == AlertSeverity.warning;
    final isResolved = alert.status == AlertStatus.resolved;

    final bgColor = isSolidCrimson
        ? palette.field.critical
        : palette.colors.canvas;
    final fgColor = isSolidCrimson ? palette.field.ink : palette.colors.ink;
    final mutedColor = isSolidCrimson
        ? palette.field.muted
        : palette.colors.muted;
    final edgeColor = isAckCritical
        ? palette.status.critical.fill
        : isWarning
        ? palette.status.warning.fill
        : null;

    final iconData = isResolved
        ? Icons.check_circle_rounded
        : alert.severity.isHighPriority
        ? Icons.report_rounded
        : isWarning
        ? Icons.warning_rounded
        : Icons.info_rounded;
    final iconColor = isSolidCrimson
        ? palette.field.ink
        : isResolved
        ? palette.status.ok.fill
        : alert.severity.isHighPriority
        ? palette.status.critical.fill
        : isWarning
        ? palette.status.warning.fill
        : palette.colors.muted;

    return Container(
      key: const ValueKey<String>('alert_detail_header'),
      width: double.infinity,
      decoration: BoxDecoration(
        color: bgColor,
        border: isSolidCrimson
            ? null
            : Border(
                left: edgeColor != null
                    ? BorderSide(color: edgeColor, width: 6)
                    : BorderSide.none,
                bottom: BorderSide(color: palette.colors.line),
              ),
      ),
      padding: EdgeInsets.fromLTRB(
        ShiftSpacing.side,
        MediaQuery.paddingOf(context).top + 8,
        ShiftSpacing.side,
        ShiftSpacing.large,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              ShiftCircleButton(
                icon: Icons.chevron_left_rounded,
                tooltip: 'Back',
                onPressed: onBack,
                onField: isSolidCrimson,
                size: 40,
              ),
              const Spacer(),
              ShiftCircleButton(
                icon: Icons.ios_share_rounded,
                tooltip: 'Share',
                onPressed: onShare,
                onField: isSolidCrimson,
                size: 40,
              ),
            ],
          ),
          const SizedBox(height: 18),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(iconData, size: 32, color: iconColor),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      alert.title,
                      style: ShiftTypography.narrow.alertTitle.toTextStyle(
                        color: fgColor,
                        platform: palette.platform,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      summary,
                      style: ShiftTypography.body.toTextStyle(
                        color: mutedColor,
                        platform: palette.platform,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _AlertDiagnosticTimeline extends StatelessWidget {
  const _AlertDiagnosticTimeline({
    required this.alert,
    required this.now,
    required this.isSnoozed,
    this.durationLabel,
  });

  final AlertRecord alert;
  final DateTime now;
  final bool isSnoozed;
  final String? durationLabel;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final isHigh = alert.severity.isHighPriority;
    final isWarning = alert.severity == AlertSeverity.warning;
    final accentColor = isHigh
        ? palette.status.critical.fill
        : isWarning
        ? palette.status.warning.fill
        : palette.colors.brandFill;
    final washColor = isHigh
        ? palette.redWash
        : isWarning
        ? palette.amberWash
        : palette.colors.subtle.withValues(alpha: 0.45);
    final triggerAt = alert.triggeredAt;
    final preStart = triggerAt?.subtract(const Duration(minutes: 30));
    final hasMetric =
        alert.metricName != null &&
        alert.metricName!.trim().isNotEmpty &&
        alert.metricValue != null;
    final stateLabel = alert.resolvedAt != null
        ? 'Resolved'
        : isSnoozed
        ? 'Snoozed'
        : alert.acknowledgedAt != null
        ? 'Acknowledged'
        : alert.escalatedAt != null
        ? 'Escalated'
        : 'Open';

    return Container(
      key: const ValueKey<String>('alert_detail_diagnostic_timeline'),
      color: palette.colors.canvas,
      padding: const EdgeInsets.only(top: 14, bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
            child: Row(
              children: <Widget>[
                const Spacer(flex: 6),
                if (triggerAt != null)
                  Text(
                    formatShortTime(triggerAt),
                    style: ShiftTypography.label.toTextStyle(
                      color: palette.colors.ink,
                      platform: palette.platform,
                      weightOverride: FontWeight.w700,
                    ),
                  ),
                const Spacer(flex: 3),
                Text(
                  alert.resolvedAt != null
                      ? formatShortTime(alert.resolvedAt!)
                      : 'now',
                  style: ShiftTypography.label.toTextStyle(
                    color: palette.colors.muted,
                    platform: palette.platform,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          if (hasMetric) ...<Widget>[
            _DiagnosticLane(
              label: alert.metricName!,
              valueText: alert.thresholdValue != null
                  ? '${alert.metricValue} / ${alert.thresholdValue}'
                  : '${alert.metricValue}',
              valueColor: accentColor,
              accentColor: accentColor,
              washColor: washColor,
              isMetricLane: true,
              metricValue: alert.metricValue,
              thresholdValue: alert.thresholdValue,
            ),
            const ShiftHairlineDivider(indent: ShiftSpacing.side),
          ],
          _DiagnosticLane(
            label: 'Alert state',
            valueText: durationLabel != null
                ? '$stateLabel · $durationLabel'
                : stateLabel,
            valueColor: palette.colors.ink,
            accentColor: accentColor,
            washColor: washColor,
            isMetricLane: false,
          ),
          if (preStart != null && triggerAt != null) ...<Widget>[
            const SizedBox(height: 4),
            Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: ShiftSpacing.side,
              ),
              child: Row(
                children: <Widget>[
                  Text(
                    formatShortTime(preStart),
                    style: ShiftTypography.caption.toTextStyle(
                      color: palette.colors.muted,
                      platform: palette.platform,
                    ),
                  ),
                  const Spacer(flex: 3),
                  Text(
                    formatShortTime(preStart.add(const Duration(minutes: 15))),
                    style: ShiftTypography.caption.toTextStyle(
                      color: palette.colors.muted,
                      platform: palette.platform,
                    ),
                  ),
                  const Spacer(flex: 6),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _DiagnosticLane extends StatelessWidget {
  const _DiagnosticLane({
    required this.label,
    required this.valueText,
    required this.valueColor,
    required this.accentColor,
    required this.washColor,
    required this.isMetricLane,
    this.metricValue,
    this.thresholdValue,
  });

  final String label;
  final String valueText;
  final Color valueColor;
  final Color accentColor;
  final Color washColor;
  final bool isMetricLane;
  final double? metricValue;
  final double? thresholdValue;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return SizedBox(
      height: 58,
      child: Stack(
        children: <Widget>[
          Positioned.fill(
            child: CustomPaint(
              painter: _LanePainter(
                accentColor: accentColor,
                washColor: washColor,
                lineColor: palette.colors.line,
                inkColor: palette.colors.ink,
                isMetricLane: isMetricLane,
                metricValue: metricValue,
                thresholdValue: thresholdValue,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              ShiftSpacing.side,
              8,
              ShiftSpacing.side,
              0,
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  flex: 6,
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ShiftTypography.label.toTextStyle(
                      color: palette.colors.ink,
                      platform: palette.platform,
                      weightOverride: FontWeight.w600,
                    ),
                  ),
                ),
                Expanded(
                  flex: 4,
                  child: Text(
                    valueText,
                    textAlign: TextAlign.right,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ShiftTypography.label.toTextStyle(
                      color: valueColor,
                      platform: palette.platform,
                      weightOverride: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _LanePainter extends CustomPainter {
  _LanePainter({
    required this.accentColor,
    required this.washColor,
    required this.lineColor,
    required this.inkColor,
    required this.isMetricLane,
    this.metricValue,
    this.thresholdValue,
  });

  final Color accentColor;
  final Color washColor;
  final Color lineColor;
  final Color inkColor;
  final bool isMetricLane;
  final double? metricValue;
  final double? thresholdValue;

  @override
  void paint(Canvas canvas, Size size) {
    final triggerX = size.width * 0.64;
    final baseY = size.height - 4;

    // Post-trigger shaded region matching alert-light.png.
    canvas.drawRect(
      Rect.fromLTRB(triggerX, 0, size.width, size.height),
      Paint()..color = washColor,
    );

    // Baseline rule across lane.
    canvas.drawLine(
      Offset(ShiftSpacing.side, baseY),
      Offset(size.width, baseY),
      Paint()
        ..color = lineColor
        ..strokeWidth = 1,
    );

    // Vertical trigger line.
    canvas.drawLine(
      Offset(triggerX, 0),
      Offset(triggerX, size.height),
      Paint()
        ..color = inkColor.withValues(alpha: 0.55)
        ..strokeWidth = 1.5,
    );

    if (isMetricLane) {
      final rawThreshold = thresholdValue;
      final threshold = rawThreshold != null && rawThreshold.isFinite
          ? rawThreshold
          : 0.0;
      final rawValue = metricValue;
      final value = rawValue != null && rawValue.isFinite
          ? rawValue
          : threshold;
      final maxRef = (value > threshold ? value : threshold).clamp(
        1.0,
        double.infinity,
      );
      final thresholdY = baseY - (threshold / maxRef).clamp(0.15, 0.72) * 26;
      final valueY = baseY - (value / maxRef).clamp(0.25, 0.92) * 26;

      // Dashed threshold line before and after trigger when present.
      if (threshold > 0) {
        final threshPaint = Paint()
          ..color = accentColor.withValues(alpha: 0.55)
          ..strokeWidth = 1;
        for (double x = ShiftSpacing.side; x < size.width; x += 6) {
          canvas.drawLine(
            Offset(x, thresholdY),
            Offset((x + 3).clamp(0, size.width), thresholdY),
            threshPaint,
          );
        }
      }

      // Post-trigger filled band up to the alert value level.
      final bandRect = Rect.fromLTRB(triggerX, valueY, size.width, baseY);
      canvas.drawRect(
        bandRect,
        Paint()..color = accentColor.withValues(alpha: 0.18),
      );
      canvas.drawLine(
        Offset(triggerX, valueY),
        Offset(size.width, valueY),
        Paint()
          ..color = accentColor
          ..strokeWidth = 2,
      );
    } else {
      // Status lane: flat baseline before trigger, solid step after trigger.
      final stepTop = baseY - 22;
      canvas.drawRect(
        Rect.fromLTRB(triggerX, stepTop, size.width, baseY),
        Paint()..color = accentColor.withValues(alpha: 0.22),
      );
      canvas.drawLine(
        Offset(triggerX, stepTop),
        Offset(size.width, stepTop),
        Paint()
          ..color = accentColor
          ..strokeWidth = 2,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _LanePainter oldDelegate) {
    return oldDelegate.accentColor != accentColor ||
        oldDelegate.washColor != washColor ||
        oldDelegate.isMetricLane != isMetricLane ||
        oldDelegate.metricValue != metricValue ||
        oldDelegate.thresholdValue != thresholdValue;
  }
}

class _AlertFloatingActionBar extends StatelessWidget {
  const _AlertFloatingActionBar({
    required this.alert,
    required this.isSnoozed,
    required this.onAcknowledge,
    required this.onResolve,
    required this.onSnoozeOrUnsnooze,
    required this.onMore,
  });

  final AlertRecord alert;
  final bool isSnoozed;
  final VoidCallback onAcknowledge;
  final VoidCallback onResolve;
  final VoidCallback onSnoozeOrUnsnooze;
  final VoidCallback onMore;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final isUnacked = alert.status.isUnacknowledgedOpen;
    return Container(
      key: const ValueKey<String>('alert_detail_action_bar'),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: <Color>[
            palette.colors.canvas.withValues(alpha: 0.0),
            palette.colors.canvas.withValues(alpha: 0.94),
            palette.colors.canvas,
          ],
          stops: const <double>[0.0, 0.35, 1.0],
        ),
      ),
      child: SafeArea(
        top: false,
        minimum: const EdgeInsets.fromLTRB(
          ShiftSpacing.side,
          20,
          ShiftSpacing.side,
          12,
        ),
        child: Row(
          children: <Widget>[
            Expanded(
              child: FilledButton(
                key: ValueKey<String>(
                  isUnacked
                      ? 'alert_detail_ack_button'
                      : 'alert_detail_resolve_button',
                ),
                style: FilledButton.styleFrom(
                  backgroundColor: palette.colors.ink,
                  foregroundColor: palette.colors.surface,
                  shape: const StadiumBorder(),
                  minimumSize: const Size.fromHeight(54),
                  elevation: 0,
                  textStyle: ShiftTypography.button.toTextStyle(
                    platform: palette.platform,
                    weightOverride: FontWeight.w600,
                  ),
                ),
                onPressed: isUnacked ? onAcknowledge : onResolve,
                child: Text(isUnacked ? 'Acknowledge' : 'Resolve'),
              ),
            ),
            const SizedBox(width: ShiftSpacing.betweenButtons),
            ShiftCircleButton(
              key: ValueKey<String>(
                isSnoozed
                    ? 'alert_detail_unsnooze_button'
                    : 'alert_detail_snooze_button',
              ),
              icon: isSnoozed
                  ? Icons.notifications_active_outlined
                  : Icons.notifications_paused_outlined,
              tooltip: isSnoozed ? 'Unsnooze' : 'Snooze',
              size: 54,
              onPressed: onSnoozeOrUnsnooze,
            ),
            const SizedBox(width: ShiftSpacing.betweenButtons),
            ShiftCircleButton(
              key: const ValueKey<String>('alert_detail_more_button'),
              icon: Icons.more_horiz_rounded,
              tooltip: 'More actions',
              size: 54,
              onPressed: onMore,
            ),
          ],
        ),
      ),
    );
  }
}
