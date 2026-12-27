import 'package:material_ui/material_ui.dart';

import '../../core/models/panel_data.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/shift_states.dart';
import 'map_layer_plan.dart';
import 'map_panel_widget.dart';
import 'panel_charts.dart';
import 'panel_tables.dart';

/// Dispatches all 11 mobile dashboard panel kinds and [PanelError] states
/// with strict per-panel error isolation.
class PanelRenderer extends StatelessWidget {
  const PanelRenderer({
    super.key,
    required this.envelope,
    this.mapPayloads = const {},
    this.adminBasemap,
    this.onRetry,
    this.onFeatureLink,
    this.headlessMap = false,
  });

  final PanelEnvelope envelope;
  final Map<String, RawMapLayerPayload> mapPayloads;
  final Map<String, Object?>? adminBasemap;
  final VoidCallback? onRetry;
  final MapFeatureLinkHandler? onFeatureLink;
  final bool headlessMap;

  @override
  Widget build(BuildContext context) {
    final error = envelope.error;
    if (error != null) {
      return PanelErrorView(error: error, onRetry: onRetry);
    }

    final data = envelope.data;
    if (data == null) {
      return PanelErrorView(
        error: const PanelError(
          code: 'query_failed',
          message: 'No data was returned for this panel.',
        ),
        onRetry: onRetry,
      );
    }

    return switch (data) {
      final ValuePanelData d => ValuePanelChart(data: d),
      final KpiGridPanelData d => KpiGridPanelView(data: d),
      final GaugePanelData d => GaugePanelChart(data: d),
      final AvailabilityPanelData d => AvailabilityPanelChart(data: d),
      final SeriesPanelData d => SeriesPanelChart(data: d),
      final CategoriesPanelData d => CategoriesPanelChart(data: d),
      final StatusListPanelData d => StatusListPanelView(data: d),
      final TablePanelData d => TablePanelView(
        data: d,
        onFeatureLink: onFeatureLink,
      ),
      final PivotPanelData d => PivotPanelView(data: d),
      final MapPanelData d => MapPanelWidget(
        data: d,
        payloads: mapPayloads,
        adminBasemap: adminBasemap,
        onFeatureLink: onFeatureLink,
        headless: headlessMap,
      ),
      final UnsupportedPanelData d => UnsupportedPanelView(kind: d.kind),
    };
  }
}

/// Renders a plain-language panel error (`forbidden`, `starrocks_required`,
/// `query_failed`, or unknown codes) without affecting sibling panels.
class PanelErrorView extends StatelessWidget {
  const PanelErrorView({super.key, required this.error, this.onRetry});

  final PanelError error;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final (icon, headline, body) = switch (error.code) {
      'forbidden' => (
        Icons.lock_outline_rounded,
        'You do not have access to this panel',
        'Ask an administrator if you need permission to view this data.',
      ),
      'starrocks_required' => (
        Icons.swap_horiz_rounded,
        ShiftNoStarRocksView.headline,
        'Enable flow and warehouse recording on this server to view this panel.',
      ),
      _ => (
        Icons.error_outline_rounded,
        'Could not load this panel',
        sanitizeShiftErrorMessage(error.message),
      ),
    };

    final showRetry =
        onRetry != null &&
        error.code != 'forbidden' &&
        error.code != 'starrocks_required';

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: ShiftSpacing.small),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Icon(
                icon,
                size: 20,
                color: error.code == 'query_failed'
                    ? palette.status.critical.foreground
                    : palette.colors.muted,
              ),
              const SizedBox(width: ShiftSpacing.small),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      headline,
                      style: ShiftTypography.label.toTextStyle(
                        color: palette.colors.ink,
                        platform: palette.platform,
                        weightOverride: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      body,
                      style: ShiftTypography.caption.toTextStyle(
                        color: palette.colors.muted,
                        platform: palette.platform,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (showRetry) ...<Widget>[
            const SizedBox(height: ShiftSpacing.small),
            OutlinedButton(onPressed: onRetry, child: const Text('Try again')),
          ],
        ],
      ),
    );
  }
}

/// Renders an `unsupported` panel kind while preserving the unknown kind name.
class UnsupportedPanelView extends StatelessWidget {
  const UnsupportedPanelView({super.key, required this.kind});

  final String kind;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Icon(Icons.widgets_outlined, size: 20, color: palette.colors.muted),
        const SizedBox(width: ShiftSpacing.small),
        Expanded(
          child: Text(
            'This panel type ($kind) is not supported in the mobile app yet. Open it on the web dashboard.',
            style: ShiftTypography.detail.toTextStyle(
              color: palette.colors.muted,
              platform: palette.platform,
            ),
          ),
        ),
      ],
    );
  }
}
