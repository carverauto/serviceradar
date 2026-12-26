import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/models/alert.dart';
import '../../core/models/json_helpers.dart';
import '../../core/queries/query_builder.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/shift_rows.dart';
import '../../widgets/shift_states.dart';
import '../scale/scale_anomaly_detail.dart';
import '../scale/scale_shared.dart';

/// Resolves a non-`sr:` hostname on [ctx] to a canonical `sr:...` device UID
/// via SRQL (`in:devices hostname:"..." limit:2`) before running metric queries.
Future<String?> resolveAlertAnomalyDeviceUid(
  Future<List<Map<String, Object?>>> Function(String query) runQuery,
  AlertAnomalyContext ctx,
) async {
  final raw = ctx.deviceUid?.trim();
  if (raw == null || raw.isEmpty) return null;
  if (raw.startsWith('sr:')) return raw;
  final agent = ctx.reportingAgent?.trim();
  final suffix = (agent != null && agent.isNotEmpty)
      ? ' agent_id:${srqlQuote(agent)}'
      : '';
  final query = 'in:devices hostname:${srqlQuote(raw)}$suffix limit:2';
  try {
    final rows = await runQuery(query);
    if (rows.length == 1) {
      final uid = asString(rows.first['uid'])?.trim();
      if (uid != null && uid.startsWith('sr:')) return uid;
    }
  } catch (_) {
    // Fall back to the original identifier if hostname lookup fails.
  }
  return raw;
}

/// Loads the triggering anomaly's chart evidence using [runQuery].
Future<ScaleAnomalyItem?> loadAlertAnomalyChart(
  AlertRecord alert,
  AlertAnomalyContext ctx, {
  required Future<List<Map<String, Object?>>> Function(String query) runQuery,
}) async {
  final rawDevice = ctx.deviceUid?.trim();
  final resolvedUid = await resolveAlertAnomalyDeviceUid(runQuery, ctx);
  final resolvedName =
      (rawDevice != null &&
          rawDevice.isNotEmpty &&
          !isRawSrDeviceId(rawDevice) &&
          resolvedUid != rawDevice)
      ? rawDevice
      : null;
  final baseItem = ctx.toScaleAnomalyItem(
    resolvedDeviceUid: resolvedUid,
    resolvedDeviceName: resolvedName,
  );
  if (baseItem.effectiveAnomalyAt == null) return baseItem;
  return loadAnomalyEvidenceWithRunner(
    baseItem,
    runQuery: runQuery,
    tags: ctx.tags,
  );
}

/// Prominent Shift section displayed on [AlertDetailScreen] when an alert was
/// triggered by an anomaly or carries enough metric/device/time context.
class AlertAnomalySection extends StatelessWidget {
  const AlertAnomalySection({
    super.key,
    required this.alert,
    required this.anomaly,
    this.item,
    this.loading = false,
    this.failed = false,
    this.now,
  });

  final AlertRecord alert;
  final AlertAnomalyContext anomaly;
  final ScaleAnomalyItem? item;
  final bool loading;
  final bool failed;
  final DateTime? now;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final title = anomaly.displayTitle;
    final subtitle = anomaly.detailSubtitle;
    final unit = (item != null && item!.unit.trim().isNotEmpty)
        ? item!.unit.trim()
        : inferAnomalyUnit(
            metricName: anomaly.metricName,
            metricClass: anomaly.metricClass,
          );
    final currentValue = item?.currentValue ?? alert.metricValue;
    final usualValue = item?.usualValue ?? alert.thresholdValue;
    final centerTime =
        anomaly.triggeredAt ??
        item?.effectiveAnomalyAt ??
        (now ?? DateTime.now()).toUtc();
    final series = item?.series ?? const <AnomalyEvidencePoint>[];
    final halfSpan = item?.windowHalfSpan ?? const Duration(minutes: 30);

    return Column(
      key: const ValueKey<String>('alert_detail_anomaly_section'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const ShiftSectionHeader(title: 'Triggering anomaly'),
        Container(
          decoration: BoxDecoration(
            color: palette.colors.surface,
            border: Border(
              top: BorderSide(color: palette.colors.line),
              bottom: BorderSide(color: palette.colors.line),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  ShiftSpacing.side,
                  ShiftSpacing.medium,
                  ShiftSpacing.side,
                  ShiftSpacing.small,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      title,
                      style: ShiftTypography.title.toTextStyle(
                        color: palette.colors.ink,
                        platform: palette.platform,
                      ),
                    ),
                    if (subtitle != null && subtitle.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        style: ShiftTypography.caption.toTextStyle(
                          color: palette.colors.muted,
                          platform: palette.platform,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (loading)
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    ShiftSpacing.side,
                    ShiftSpacing.xsmall,
                    ShiftSpacing.side,
                    ShiftSpacing.medium,
                  ),
                  child: ShiftSkeleton.block(
                    key: const ValueKey<String>('alert_anomaly_loading'),
                    height: 180,
                  ),
                )
              else ...<Widget>[
                if (currentValue != null && usualValue != null) ...<Widget>[
                  const ShiftHairlineDivider(indent: ShiftSpacing.side),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      ShiftSpacing.side,
                      ShiftSpacing.small,
                      ShiftSpacing.side,
                      0,
                    ),
                    child: Text(
                      'Now vs usual',
                      style: ShiftTypography.caption.toTextStyle(
                        color: palette.colors.muted,
                        platform: palette.platform,
                        weightOverride: FontWeight.w600,
                      ),
                    ),
                  ),
                  _NowVsUsualBars(
                    currentValue: currentValue,
                    usualValue: usualValue,
                    unit: unit,
                  ),
                ] else if (currentValue != null) ...<Widget>[
                  const ShiftHairlineDivider(indent: ShiftSpacing.side),
                  ScaleSummaryRow(
                    title: 'Observed value',
                    value: formatAnomalyValue(currentValue, unit: unit),
                  ),
                ],
                const ShiftHairlineDivider(indent: ShiftSpacing.side),
                if (series.isNotEmpty) ...<Widget>[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      ShiftSpacing.side,
                      ShiftSpacing.small,
                      ShiftSpacing.side,
                      0,
                    ),
                    child: Text(
                      'The dashed line marks when the alert triggered.',
                      style: ShiftTypography.caption.toTextStyle(
                        color: palette.colors.muted,
                        platform: palette.platform,
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.only(
                      top: ShiftSpacing.small,
                      bottom: ShiftSpacing.medium,
                    ),
                    child: ScaleAnomalyCenteredChart(
                      anomalyAt: centerTime,
                      windowHalfSpan: halfSpan,
                      series: series,
                      usualValue: usualValue,
                      unit: unit,
                    ),
                  ),
                ] else
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      ShiftSpacing.side,
                      ShiftSpacing.medium,
                      ShiftSpacing.side,
                      ShiftSpacing.medium,
                    ),
                    child: Text(
                      failed
                          ? 'Could not load measurement history right now.'
                          : 'No measurement history returned for this window',
                      key: const ValueKey<String>('alert_anomaly_empty_note'),
                      style: ShiftTypography.detail.toTextStyle(
                        color: palette.colors.muted,
                        platform: palette.platform,
                      ),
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

class _NowVsUsualBars extends StatelessWidget {
  const _NowVsUsualBars({
    required this.currentValue,
    required this.usualValue,
    required this.unit,
  });

  final double currentValue;
  final double usualValue;
  final String unit;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final maxVal = math.max(
      math.max(currentValue.abs(), usualValue.abs()),
      1.0,
    );

    return Column(
      children: <Widget>[
        ScaleMetricBarRow(
          label: 'Now',
          value: currentValue.abs(),
          maxValue: maxVal,
          formattedValue: formatAnomalyValue(currentValue, unit: unit),
          valueWidth: 92,
          barColor: palette.status.critical.fill,
        ),
        const ShiftHairlineDivider(indent: ShiftSpacing.side),
        ScaleMetricBarRow(
          label: 'Usual',
          value: usualValue.abs(),
          maxValue: maxVal,
          formattedValue: formatAnomalyValue(usualValue, unit: unit),
          valueWidth: 92,
          barColor: palette.status.unknown.fill,
        ),
      ],
    );
  }
}
